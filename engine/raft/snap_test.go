package raft

import (
	"bytes"
	"errors"
	"fmt"
	"testing"

	"naylamp/engine/cluster"
)

// makeSnapLeader builds a leader of a three node cluster by feeding it the
// votes directly, proposes and commits entries through acked responses from
// node 2, then compacts through the given index. It returns the leader
// holding a snapshot whose image is a recognizable byte pattern.
func makeSnapLeader(t *testing.T, seed uint64, entries int, compactTo uint64, imageSize int) *Raft {
	t.Helper()
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(seed), DefaultOptions())
	if err != nil {
		t.Fatalf("new leader: %v", err)
	}
	// A real election now begins with a pre-vote round: the fired timer
	// sends MsgPreVote and the node stays a follower until a majority
	// would grant it. The helper answers those asks so the round reaches
	// quorum and the real campaign starts.
	for i := 0; i < 40 && r.Role() == RoleFollower; i++ {
		for _, m := range r.Tick().Msgs {
			if m.Kind == MsgPreVote {
				r.Step(Message{Kind: MsgPreVoteResp, From: 2, To: 1, Term: m.Term, Granted: true})
			}
		}
	}
	if r.Role() != RoleCandidate {
		t.Fatalf("never campaigned")
	}
	r.Step(Message{Kind: MsgVoteResp, From: 2, To: 1, Term: r.Term(), Granted: true})
	if r.Role() != RoleLeader {
		t.Fatalf("vote grant did not elect")
	}
	for i := range entries {
		if _, _, perr := r.Propose(fmt.Appendf(nil, "e%d", i+1)); perr != nil {
			t.Fatalf("propose %d: %v", i, perr)
		}
	}
	// Node 2 acks everything: majority of two commits the whole log.
	r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: r.Term(), Granted: true, LastIndex: r.LastIndex()})
	if r.hs.Commit != r.LastIndex() {
		t.Fatalf("commit did not advance: %d vs %d", r.hs.Commit, r.LastIndex())
	}
	image := bytes.Repeat([]byte{0xA5}, imageSize)
	term, ok := r.log.Term(compactTo)
	if !ok {
		t.Fatalf("no term at compaction point %d", compactTo)
	}
	if cerr := r.Compact(compactTo, term, image); cerr != nil {
		t.Fatalf("compact: %v", cerr)
	}
	return r
}

// pump delivers up to budget messages between the leader and one follower,
// dropping node 3 traffic on the floor. When there is none left it ticks the
// leader until it sends one, because what recovers a lost message is the next
// heartbeat and not every tick has one. The filter may swallow or duplicate
// specific deliveries to exercise loss and reordering; it receives each message
// and returns how many times to deliver it.
func pump(t *testing.T, leader, follower *Raft, budget int, filter func(Message) int) []*Snapshot {
	t.Helper()
	var installed []*Snapshot
	queue := []Message{}
	drain := func(rd Ready) {
		if rd.Snapshot != nil {
			installed = append(installed, rd.Snapshot)
		}
		queue = append(queue, rd.Msgs...)
	}
	for range budget {
		for ticks := 0; len(queue) == 0 && ticks < leader.opts.HeartbeatTicks; ticks++ {
			drain(leader.Tick())
		}
		if len(queue) == 0 {
			t.Fatalf("the leader sent nothing in %d ticks", leader.opts.HeartbeatTicks)
		}
		m := queue[0]
		queue = queue[1:]
		times := 1
		if filter != nil {
			times = filter(m)
		}
		for range times {
			switch m.To {
			case follower.ID():
				drain(follower.Step(m))
			case leader.ID():
				drain(leader.Step(m))
			}
		}
	}
	return installed
}

// TestSnap_BehindFollowerInstallsAndResumes is the happy path: a fresh
// follower whose needed entries were compacted receives the image in
// multiple chunks, installs it exactly once through Ready, and then resumes
// normal replication past the snapshot.
func TestSnap_BehindFollowerInstallsAndResumes(t *testing.T) {
	leader := makeSnapLeader(t, 21, 6, 5, 3*snapChunkSize/2) // forces two chunks
	cfg := leader.cfg
	follower, err := New(2, cfg, testRNG(22), DefaultOptions())
	if err != nil {
		t.Fatalf("new follower: %v", err)
	}
	installed := pump(t, leader, follower, 200, nil)
	if len(installed) != 1 {
		t.Fatalf("snapshot handed %d times, want exactly 1", len(installed))
	}
	if installed[0].Index != 5 || len(installed[0].Data) != 3*snapChunkSize/2 {
		t.Fatalf("wrong image installed: index=%d size=%d", installed[0].Index, len(installed[0].Data))
	}
	if follower.LastIndex() != leader.LastIndex() {
		t.Fatalf("follower did not catch up: %d vs %d", follower.LastIndex(), leader.LastIndex())
	}
	if follower.hs.Commit < 5 {
		t.Fatalf("commit floor below snapshot: %d", follower.hs.Commit)
	}
	// Replication continues normally past the snapshot.
	if _, _, perr := leader.Propose([]byte("after")); perr != nil {
		t.Fatalf("propose after: %v", perr)
	}
	pump(t, leader, follower, 100, nil)
	if e, ok := follower.log.Entry(follower.LastIndex()); !ok || string(e.Data) != "after" {
		t.Fatalf("post-snapshot replication broken: %+v ok=%v", e, ok)
	}

	// After convergence the next entry for this follower is the one after the
	// leader's last, and a second copy of its answer sends nothing.
	if got := leader.followers[follower.ID()].next; got != leader.LastIndex()+1 {
		t.Fatalf("the next entry for the follower is %d, want %d", got, leader.LastIndex()+1)
	}
	rd := leader.Step(Message{Kind: MsgAppResp, From: follower.ID(), To: leader.ID(),
		Term: leader.Term(), Granted: true, LastIndex: follower.LastIndex()})
	if len(rd.Msgs) != 0 {
		t.Fatalf("duplicate ack triggered a resend: %+v", rd.Msgs)
	}
}

// TestSnap_LossAndDuplicationResyncViaOffset exercises the transport being
// hostile: the first chunk is dropped once (heartbeat retransmission must
// recover it) and then delivered twice (the duplicate must be refused with
// the expected offset, resyncing the sender without restarting).
func TestSnap_LossAndDuplicationResyncViaOffset(t *testing.T) {
	leader := makeSnapLeader(t, 31, 6, 5, 3*snapChunkSize/2)
	follower, err := New(2, leader.cfg, testRNG(32), DefaultOptions())
	if err != nil {
		t.Fatalf("new follower: %v", err)
	}
	// Only the chunks of this follower count. The leader sends one to the third
	// member of the group too, which is not here, and to drop that one would drop
	// nothing.
	dropped, doubled := 0, 0
	installed := pump(t, leader, follower, 400, func(m Message) int {
		if m.Kind != MsgSnap || m.Offset != 0 || m.To != follower.ID() {
			return 1
		}
		if dropped == 0 {
			dropped++
			return 0 // dropped: only the tick-driven retransmission recovers
		}
		doubled++
		return 2 // duplicated: the second copy must be refused and resync
	})
	if dropped != 1 || doubled == 0 {
		t.Fatalf("the first chunk was dropped %d times and doubled %d times, want 1 and at least 1", dropped, doubled)
	}
	if len(installed) != 1 || installed[0].Index != 5 {
		t.Fatalf("install under loss and duplication failed: %+v", installed)
	}
	if follower.LastIndex() != leader.LastIndex() {
		t.Fatalf("follower did not converge: %d vs %d", follower.LastIndex(), leader.LastIndex())
	}
}

// TestSnap_ALateSnapshotIsNotInstalled gives a follower a snapshot whose position
// it has committed already, after installing that snapshot and after going past
// it with entries. It keeps its state and says how far it is, which ends the
// transfer on the leader.
func TestSnap_ALateSnapshotIsNotInstalled(t *testing.T) {
	leader := makeSnapLeader(t, 41, 4, 3, 10)
	follower, err := New(2, leader.cfg, testRNG(42), DefaultOptions())
	if err != nil {
		t.Fatalf("new follower: %v", err)
	}
	pump(t, leader, follower, 200, nil)
	if follower.log.baseIndex != 3 || follower.applied != 5 {
		t.Fatalf("the follower is at %d with its base at %d, want 5 and 3", follower.applied, follower.log.baseIndex)
	}
	for _, index := range []uint64{3, 4, 5} {
		rd := follower.Step(Message{Kind: MsgSnap, From: 1, To: 2, Term: follower.Term(),
			LogIndex: index, LogTerm: 1, Chunk: []byte("late"), Done: true, Commit: 5})
		if rd.Snapshot != nil || follower.inSnap != nil || follower.applied != 5 {
			t.Fatalf("a snapshot at %d was taken by a follower that had applied 5: %+v, now at %d", index, rd.Snapshot, follower.applied)
		}
		if len(rd.Msgs) != 1 || rd.Msgs[0].Kind != MsgAppResp || !rd.Msgs[0].Granted || rd.Msgs[0].LastIndex != 5 {
			t.Fatalf("the answer to a snapshot at %d is %+v, want that it has everything up to 5", index, rd.Msgs)
		}
	}
}

// TestSnap_OnlyAnAppendCommitsPastTheSnapshot installs a snapshot on a follower
// that has entries after it from an older leader. They were never committed,
// and the commit index that comes with the snapshot does not make them so.
func TestSnap_OnlyAnAppendCommitsPastTheSnapshot(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	f, err := New(2, cfg, testRNG(43), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	f.Step(Message{Kind: MsgApp, From: 3, To: 2, Term: 2, Commit: 3, Entries: []Entry{
		ent(1, 1), ent(2, 1), ent(3, 1), ent(4, 1), ent(5, 1), dataEnt(6, 2, "old"), dataEnt(7, 2, "old")}})
	rd := f.Step(Message{Kind: MsgSnap, From: 1, To: 2, Term: 3, LogIndex: 5, LogTerm: 1, Chunk: []byte("image"), Done: true, Commit: 9})
	if rd.Snapshot == nil || f.hs.Commit != 5 || len(rd.Committed) != 0 {
		t.Fatalf("after the snapshot at 5: commit %d, committed %+v", f.hs.Commit, rd.Committed)
	}
	rd = f.Step(Message{Kind: MsgApp, From: 1, To: 2, Term: 3, LogIndex: 5, LogTerm: 1, Commit: 9,
		Entries: []Entry{dataEnt(6, 3, "new"), dataEnt(7, 3, "new")}})
	if f.hs.Commit != 7 || len(rd.Committed) != 2 || string(rd.Committed[0].Data) != "new" || string(rd.Committed[1].Data) != "new" {
		t.Fatalf("after the append: commit %d, committed %+v", f.hs.Commit, rd.Committed)
	}
}

// TestSnap_RestoreWithSnapshotSeedsCore: a restart with a durable snapshot
// seeds the core at the snapshot position, never rehands the image or the
// restored entries, floors commit at the snapshot index, and replays the
// committed suffix through the normal path.
func TestSnap_RestoreWithSnapshotSeedsCore(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(51), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	snap := &Snapshot{Index: 4, Term: 2, Data: []byte("image")}
	entries := []Entry{dataEnt(5, 2, "e5"), dataEnt(6, 3, "e6")}
	// The persisted commit lags the snapshot on purpose: a crash between
	// installing and flushing the hard state leaves exactly this shape, and
	// the snapshot being committed state must floor it.
	if err := r.Restore(HardState{Term: 3, Commit: 3}, snap, entries); err != nil {
		t.Fatalf("restore: %v", err)
	}
	if r.LastIndex() != 6 || r.log.baseIndex != 4 {
		t.Fatalf("restored shape wrong: last=%d base=%d", r.LastIndex(), r.log.baseIndex)
	}
	if r.hs.Commit != 4 {
		t.Fatalf("commit not floored at snapshot: %d", r.hs.Commit)
	}
	rd := r.Tick()
	if rd.Snapshot != nil || len(rd.Entries) != 0 {
		t.Fatalf("restored durable state rehanded: %+v %+v", rd.Snapshot, rd.Entries)
	}
	if len(rd.Committed) != 0 {
		t.Fatalf("nothing beyond the floor should replay yet: %+v", rd.Committed)
	}
	// A leader at the current term confirms commit into the suffix; entry 5
	// then replays through the normal committed path.
	rd = r.Step(Message{Kind: MsgApp, From: 2, To: 1, Term: 3, LogIndex: 6, LogTerm: 3, Commit: 5})
	if len(rd.Committed) != 1 || rd.Committed[0].Index != 5 || string(rd.Committed[0].Data) != "e5" {
		t.Fatalf("suffix did not replay through committed: %+v", rd.Committed)
	}
}

// TestSnap_TheDiskDropsWhatTheLogDrops installs a snapshot on a follower whose log
// goes on past it with entries of an older leader, and starts the follower again.
func TestSnap_TheDiskDropsWhatTheLogDrops(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	dir := t.TempDir()
	s, _, _, _ := openForTest(t, dir)
	f, err := New(2, cfg, testRNG(47), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	save := func(rd Ready) {
		t.Helper()
		var errs []error
		if rd.First != nil {
			errs = append(errs, s.SaveHardState(*rd.First))
		}
		errs = append(errs, s.AppendEntries(rd.Entries))
		if rd.Snapshot != nil {
			errs = append(errs, s.SaveSnapshot(*rd.Snapshot))
		}
		if rd.Dirty {
			errs = append(errs, s.SaveHardState(rd.HardState))
		}
		if err := errors.Join(errs...); err != nil {
			t.Fatalf("save: %v", err)
		}
	}
	save(f.Step(Message{Kind: MsgApp, From: 3, To: 2, Term: 2, Commit: 2, Entries: []Entry{
		ent(1, 1), ent(2, 1), dataEnt(3, 2, "old"), dataEnt(4, 2, "old"), dataEnt(5, 2, "old")}}))
	save(f.Step(Message{Kind: MsgSnap, From: 1, To: 2, Term: 4, LogIndex: 3, LogTerm: 3, Chunk: []byte("image"), Done: true, Commit: 3}))
	if f.LastIndex() != 3 {
		t.Fatalf("the log ends at %d after the snapshot at 3", f.LastIndex())
	}
	if err := s.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	s, hs, snap, entries := openForTest(t, dir)
	defer func() { _ = s.Close() }()
	if snap == nil || snap.Index != 3 || len(entries) != 0 {
		t.Fatalf("the disk has the snapshot %+v and after it %+v", snap, entries)
	}
	again, err := New(2, cfg, testRNG(48), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	if err := again.Restore(hs, snap, entries); err != nil {
		t.Fatalf("restore: %v", err)
	}
}
