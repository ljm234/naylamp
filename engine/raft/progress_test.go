package raft

import (
	"bytes"
	"fmt"
	"testing"

	"naylamp/engine/cluster"
)

// TestReplicate_WritesFasterThanTheAnswers proposes an entry on every tick while
// an answer takes eight, so there are always writes on their way. What
// replication costs has to follow the number of entries, and not its square.
func TestReplicate_WritesFasterThanTheAnswers(t *testing.T) {
	const writes = 400
	h := newHarness(t, 3, 3, cluster.SimConfig{MinLatency: 4, MaxLatency: 4})
	h.waitLeader(400)
	h.quiesce(400)
	sent, msgs := h.entriesSent, h.fab.Stats().Sent
	stored := map[cluster.NodeID]int{}
	for id, n := range h.entriesStored {
		stored[id] = n
	}
	for i := 0; i < writes; i++ {
		if !h.propose(fmt.Appendf(nil, "w%d", i)) {
			t.Fatalf("write %d was refused", i)
		}
		h.tick()
	}
	h.quiesce(400)
	for _, id := range h.cfg.IDs() {
		if got := h.entriesStored[id] - stored[id]; got != writes {
			t.Errorf("the storage of node %d was handed %d entries for %d writes", id, got, writes)
		}
	}
	// No message is lost here, so each of the two followers needs one copy. The
	// margin is for a batch that is sent again while its first answer is on its
	// way, before the leader has measured how long one takes.
	if got, limit := h.entriesSent-sent, 2*writes+writes/10; got > limit {
		t.Errorf("%d copies of entries went out for %d writes to two followers, want %d at most", got, writes, limit)
	}
	// A heartbeat and its answer to each follower on every second tick, and a
	// batch and its answer for each round trip.
	if got, limit := h.fab.Stats().Sent-msgs, uint64(5*(writes+400)); got > limit {
		t.Errorf("%d messages for %d writes, want %d at most", got, writes, limit)
	}
}

// proposeAll appends one entry of each of the given sizes to a leader and
// returns the messages that left for the follower.
func proposeAll(t *testing.T, leader *Raft, to cluster.NodeID, sizes ...int) []Message {
	t.Helper()
	var out []Message
	for i, size := range sizes {
		_, rd, err := leader.Propose(bytes.Repeat([]byte{byte(i)}, size))
		if err != nil {
			t.Fatalf("propose %d: %v", i, err)
		}
		out = append(out, messagesTo(rd, to)...)
	}
	return out
}

func messagesTo(rd Ready, to cluster.NodeID) []Message {
	var out []Message
	for _, m := range rd.Msgs {
		if m.To == to {
			out = append(out, m)
		}
	}
	return out
}

// dataTo is messagesTo without the heartbeats.
func dataTo(rd Ready, to cluster.NodeID) []Message {
	var out []Message
	for _, m := range messagesTo(rd, to) {
		if m.Kind == MsgSnap || len(m.Entries) > 0 {
			out = append(out, m)
		}
	}
	return out
}

// accepted is the answer of node 2 to a leader, up to an index.
func accepted(leader *Raft, last uint64) Message {
	return Message{Kind: MsgAppResp, From: 2, To: leader.ID(), Term: leader.Term(), Granted: true, LastIndex: last}
}

// TestReplicate_OneBatchAtATime checks what a leader sends between a batch and its answer,
// which is heartbeats, and what goes in the next batch, which is everything written meanwhile.
func TestReplicate_OneBatchAtATime(t *testing.T) {
	leader := makeReadLeader(t, 71)
	first := leader.LastIndex() // the no-op, which is on its way
	if out := proposeAll(t, leader, 2, 10, 10, 10); len(out) != 0 {
		t.Fatalf("%d messages left while the answer to the first is awaited: %+v", len(out), out)
	}
	if out := dataTo(leader.Tick(), 2); len(out) != 0 {
		t.Fatalf("entries left on a tick while an answer is awaited: %+v", out)
	}
	out := messagesTo(leader.Step(accepted(leader, first)), 2)
	if len(out) != 1 || len(out[0].Entries) != 3 || out[0].LogIndex != first {
		t.Fatalf("after the answer: %+v, want the three writes in one message", out)
	}
	// A second copy of the answer, or an older one, starts nothing.
	for _, late := range []uint64{first, first, 0} {
		if again := leader.Step(accepted(leader, late)).Msgs; len(again) != 0 {
			t.Fatalf("a late answer up to %d sent %+v", late, again)
		}
	}
	if last := leader.Step(accepted(leader, first+3)).Msgs; len(last) != 0 {
		t.Fatalf("nothing is left to send, and this left: %+v", last)
	}
	if leader.hs.Commit != first+3 {
		t.Fatalf("commit %d, want %d", leader.hs.Commit, first+3)
	}
}

// TestReplicate_BatchesHaveALimit writes more than a batch takes and follows the
// batches of one follower to the end.
func TestReplicate_BatchesHaveALimit(t *testing.T) {
	leader := makeReadLeader(t, 72)
	first := leader.LastIndex()
	const third = maxBatchBytes / 3
	// Three of the first size do not fit in one batch, because each entry has a
	// header. The one that is larger than a batch goes alone.
	proposeAll(t, leader, 2, third, third, third, 2*maxBatchBytes, 5, 5)
	want := [][]uint64{{first + 1, first + 2}, {first + 3}, {first + 4}, {first + 5, first + 6}}
	at := first
	for i, w := range want {
		out := messagesTo(leader.Step(accepted(leader, at)), 2)
		if len(out) != 1 {
			t.Fatalf("batch %d: %d messages, want 1", i, len(out))
		}
		var got []uint64
		for _, e := range out[0].Entries {
			got = append(got, e.Index)
		}
		if fmt.Sprint(got) != fmt.Sprint(w) {
			t.Fatalf("batch %d has the entries %v, want %v", i, got, w)
		}
		at = w[len(w)-1]
	}
}

// TestReplicate_ALostBatchIsSentAgain drops a batch. The leader has to wait, send
// it again and wait longer each time, and go on when the answer comes.
func TestReplicate_ALostBatchIsSentAgain(t *testing.T) {
	leader := makeReadLeader(t, 73)
	leader.Step(accepted(leader, leader.LastIndex()))
	proposeAll(t, leader, 2, 10) // lost
	var at []int
	for tick := 1; tick <= 60 && len(at) < 4; tick++ {
		if out := dataTo(leader.Tick(), 2); len(out) > 0 {
			at = append(at, tick)
		}
	}
	opts := leader.opts
	if len(at) != 4 || at[0] < 2*opts.HeartbeatTicks || at[0] > 3*opts.HeartbeatTicks {
		t.Fatalf("the batch was sent again at the ticks %v", at)
	}
	for i := 1; i < len(at); i++ {
		if wait := at[i] - at[i-1]; wait < 2*opts.HeartbeatTicks || wait > opts.ElectionTicks+opts.HeartbeatTicks {
			t.Fatalf("the batch was sent again at the ticks %v", at)
		}
	}
	if at[2]-at[1] <= at[0] {
		t.Fatalf("the wait does not grow: the batch was sent again at the ticks %v", at)
	}
	leader.Step(accepted(leader, leader.LastIndex()))
	if leader.hs.Commit != leader.LastIndex() {
		t.Fatalf("commit %d of %d after the answer", leader.hs.Commit, leader.LastIndex())
	}
}

// TestReplicate_ARefusalIsRepairedOnce refuses two messages that name the same
// position, a batch and a heartbeat. The first refusal moves the leader back and
// sends a probe, and the second is about something that was repaired already.
func TestReplicate_ARefusalIsRepairedOnce(t *testing.T) {
	leader := makeReadLeader(t, 74)
	leader.Step(accepted(leader, leader.LastIndex()))
	proposeAll(t, leader, 2, 10, 10, 10)
	leader.Step(accepted(leader, leader.LastIndex()))
	proposeAll(t, leader, 2, 10)
	prev := leader.LastIndex() - 1
	refused := Message{Kind: MsgAppResp, From: 2, To: leader.ID(), Term: leader.Term(), LogIndex: prev, LastIndex: 1}
	out := messagesTo(leader.Step(refused), 2)
	if len(out) != 1 || out[0].LogIndex != 1 || len(out[0].Entries) != 0 {
		t.Fatalf("after the refusal: %+v, want a probe at 1", out)
	}
	if again := leader.Step(refused).Msgs; len(again) != 0 {
		t.Fatalf("the second refusal sent %+v", again)
	}
	// An old answer says nothing about the position of the probe, so what is
	// sent until its own answer comes carries no entries either.
	leader.Step(accepted(leader, 0))
	for i := 0; i < 4*leader.opts.HeartbeatTicks; i++ {
		if out := dataTo(leader.Tick(), 2); len(out) != 0 {
			t.Fatalf("entries left for a position that was not accepted: %+v", out)
		}
	}
	out = messagesTo(leader.Step(accepted(leader, 1)), 2)
	if len(out) != 1 || out[0].LogIndex != 1 || uint64(len(out[0].Entries)) != leader.LastIndex()-1 {
		t.Fatalf("after the probe was accepted: %+v, want every entry after 1", out)
	}
}

// TestReplicate_ABatchBelowTheCommitDoesNotMoveItBack gives a follower a batch
// that ends before its commit index, from a leader that has committed more.
func TestReplicate_ABatchBelowTheCommitDoesNotMoveItBack(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	f, err := New(2, cfg, testRNG(75), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	var entries []Entry
	for i := uint64(1); i <= 8; i++ {
		entries = append(entries, ent(i, 1))
	}
	f.Step(Message{Kind: MsgApp, From: 1, To: 2, Term: 1, Entries: entries, Commit: 5})
	if f.hs.Commit != 5 {
		t.Fatalf("commit %d, want 5", f.hs.Commit)
	}
	for _, m := range []Message{
		{Kind: MsgApp, From: 1, To: 2, Term: 1, Entries: entries[:2], Commit: 8},
		{Kind: MsgApp, From: 1, To: 2, Term: 1, Commit: 8},
	} {
		f.Step(m)
		if f.hs.Commit != 5 {
			t.Fatalf("a message that ends at %d moved the commit from 5 to %d", len(m.Entries), f.hs.Commit)
		}
	}
}

// TestReplicate_WritesDuringASnapshot writes while a follower is being sent the
// snapshot. Each chunk goes once, and the heartbeats keep the follower from
// calling an election meanwhile.
func TestReplicate_WritesDuringASnapshot(t *testing.T) {
	const chunks = 6
	leader := makeSnapLeader(t, 76, 6, 5, chunks*snapChunkSize)
	follower, err := New(2, leader.cfg, testRNG(77), DefaultOptions())
	if err != nil {
		t.Fatalf("new follower: %v", err)
	}
	sent, onTheWay := 0, []Message{}
	take := func(rd Ready) {
		for _, m := range messagesTo(rd, 2) {
			if m.Kind == MsgSnap {
				sent++
			}
			onTheWay = append(onTheWay, m)
		}
	}
	for round := 0; round < 60; round++ {
		take(leader.Tick())
		for i := 0; i < 3; i++ {
			_, rd, perr := leader.Propose([]byte("w"))
			if perr != nil {
				t.Fatalf("propose: %v", perr)
			}
			take(rd)
		}
		deliver := onTheWay
		onTheWay = nil
		for _, m := range deliver {
			for _, answer := range follower.Step(m).Msgs {
				take(leader.Step(answer))
			}
		}
		if follower.Tick(); follower.Role() != RoleFollower {
			t.Fatalf("the follower became a %v in round %d", follower.Role(), round)
		}
	}
	if sent != chunks {
		t.Errorf("%d chunks were sent for an image of %d", sent, chunks)
	}
	if follower.LastIndex() < leader.LastIndex()-6 {
		t.Errorf("the follower is at %d and the leader at %d", follower.LastIndex(), leader.LastIndex())
	}
}

// TestReplicate_TheWaitFollowsTheAnswers gives answers that take six ticks, more
// than the leader waits at first. It sends the first batch twice, learns, and
// sends the others once. When the answers are quick again the wait is short
// again, so a batch lost then does not take long to be sent again.
func TestReplicate_TheWaitFollowsTheAnswers(t *testing.T) {
	leader := makeReadLeader(t, 78)
	leader.Step(accepted(leader, leader.LastIndex()))
	copies := func(ticks int) int {
		_, rd, err := leader.Propose([]byte("w"))
		if err != nil {
			t.Fatalf("propose: %v", err)
		}
		n := len(dataTo(rd, 2))
		for i := 0; i < ticks; i++ {
			n += len(dataTo(leader.Tick(), 2))
		}
		leader.Step(accepted(leader, leader.LastIndex()))
		return n
	}
	var slow []int
	for i := 0; i < 5; i++ {
		slow = append(slow, copies(6))
	}
	if want := []int{2, 1, 1, 1, 1}; fmt.Sprint(slow) != fmt.Sprint(want) {
		t.Fatalf("with answers of six ticks the batches were sent %v times, want %v", slow, want)
	}
	copies(1)
	if n := copies(3 * leader.opts.HeartbeatTicks); n != 2 {
		t.Fatalf("after quick answers, a batch with none was sent %d times in three heartbeats, want 2", n)
	}
}

// TestReplicate_HeartbeatsGoOutWhileWriting writes on every tick to a follower
// that does not answer. Its heartbeats have to keep their rhythm, or it would
// call an election.
func TestReplicate_HeartbeatsGoOutWhileWriting(t *testing.T) {
	leader := makeReadLeader(t, 79)
	const ticks = 20
	got := 0
	for i := 0; i < ticks; i++ {
		if _, _, err := leader.Propose([]byte("w")); err != nil {
			t.Fatalf("propose: %v", err)
		}
		got += len(messagesTo(leader.Tick(), 2))
	}
	if want := ticks / leader.opts.HeartbeatTicks; got != want {
		t.Fatalf("%d messages on the ticks of %d heartbeats", got, want)
	}
}

// snapAnswer is the answer of node 2 to a chunk of the snapshot of a leader.
func snapAnswer(leader *Raft, granted bool, offset uint64) Message {
	return Message{Kind: MsgSnapResp, From: 2, To: leader.ID(), Term: leader.Term(),
		LogIndex: leader.snap.Index, Granted: granted, Offset: offset}
}

// behindTheSnapshot is a leader with a snapshot at 5 of the given number of
// chunks, and node 2 refusing what comes after the entry at has. It returns the
// message that answers the refusal.
func behindTheSnapshot(t *testing.T, seed uint64, chunks int, has uint64) (*Raft, Message) {
	t.Helper()
	leader := makeSnapLeader(t, seed, 6, 5, chunks*snapChunkSize)
	// makeSnapLeader leaves node 2 with everything, so a write goes out at once.
	_, rd, err := leader.Propose([]byte("w"))
	if err != nil || len(dataTo(rd, 2)) != 1 {
		t.Fatalf("propose: %v, %+v", err, rd.Msgs)
	}
	out := messagesTo(leader.Step(Message{Kind: MsgAppResp, From: 2, To: leader.ID(), Term: leader.Term(),
		LogIndex: leader.LastIndex() - 1, LastIndex: has}), 2)
	if len(out) != 1 {
		t.Fatalf("after the refusal: %+v", out)
	}
	return leader, out[0]
}

// TestReplicate_TheSnapshotGoesWhenItsEntryIsGone puts a follower one entry
// before the end of the snapshot. The entry it needs is the last that was
// compacted away.
func TestReplicate_TheSnapshotGoesWhenItsEntryIsGone(t *testing.T) {
	leader, out := behindTheSnapshot(t, 80, 2, 4)
	if out.Kind != MsgSnap || out.Offset != 0 {
		t.Fatalf("a follower that needs entry 5 got %+v, want the first chunk", out)
	}
	// While the snapshot goes, a heartbeat names the start of the log, which
	// the follower has, and not an entry that this leader cannot check.
	beat := leader.heartbeat(2)
	if beat.Kind != MsgApp || beat.LogIndex != 0 || beat.LogTerm != 0 {
		t.Fatalf("the heartbeat names %d at term %d, want the start of the log", beat.LogIndex, beat.LogTerm)
	}
}

// TestReplicate_AnswersToChunks gives a leader the answers to the chunks of a
// snapshot late, twice and out of order.
func TestReplicate_AnswersToChunks(t *testing.T) {
	leader, _ := behindTheSnapshot(t, 81, 4, 2)
	const size = snapChunkSize
	for _, step := range []struct {
		name    string
		granted bool
		offset  uint64
		want    []uint64 // the offsets of the chunks that leave
	}{
		{"the first chunk is accepted", true, size, []uint64{size}},
		{"the same answer again", true, size, nil},
		{"the second is accepted", true, 2 * size, []uint64{2 * size}},
		{"the first answer once more", true, size, nil},
		{"a refusal that asks for the chunk on its way", false, 2 * size, nil},
		{"a refusal that asks to begin again", false, 0, []uint64{0}},
	} {
		var got []uint64
		for _, m := range messagesTo(leader.Step(snapAnswer(leader, step.granted, step.offset)), 2) {
			if m.Kind != MsgSnap {
				t.Fatalf("%s: %+v", step.name, m)
			}
			got = append(got, m.Offset)
		}
		if fmt.Sprint(got) != fmt.Sprint(step.want) {
			t.Fatalf("%s: the chunks at %v left, want %v", step.name, got, step.want)
		}
	}
}

// TestReplicate_EntriesFollowTheSnapshot ends a transfer in the two ways there
// are: the last chunk is accepted, or a late answer shows that the follower had
// the entries all along. The entries after it leave at once in both.
func TestReplicate_EntriesFollowTheSnapshot(t *testing.T) {
	for _, end := range []struct {
		name string
		last func(*Raft) Message
		from uint64
	}{
		{"the image arrived", func(l *Raft) Message { return snapAnswer(l, true, 2*snapChunkSize) }, 5},
		{"it had the entries", func(l *Raft) Message { return accepted(l, 6) }, 6},
	} {
		leader, _ := behindTheSnapshot(t, 82, 2, 2)
		out := messagesTo(leader.Step(end.last(leader)), 2)
		if len(out) != 1 || out[0].Kind != MsgApp || out[0].LogIndex != end.from ||
			uint64(len(out[0].Entries)) != leader.LastIndex()-end.from {
			t.Fatalf("%s: %+v, want the entries after %d", end.name, out, end.from)
		}
	}
}
