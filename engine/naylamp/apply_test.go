package naylamp

import (
	"testing"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/raft"
)

// laterNode opens a group of one that applies later, and takes it to office with
// nothing left to apply.
func laterNode(t *testing.T) *Node {
	t.Helper()
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	n, err := OpenNode(t.TempDir(), 1, cfg, 3, testRNG(91), NodeOptions{ApplyLater: true})
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = n.Close() })
	if !tickToLeader(t, n, 200) {
		t.Fatal("a group of one has no leader")
	}
	applyAll(t, n)
	return n
}

// applyAll calls Apply until nothing is left, and returns what it answered.
func applyAll(t *testing.T, n *Node) [][]byte {
	t.Helper()
	var out [][]byte
	for n.HasWork() {
		frames, err := n.Apply()
		if err != nil {
			t.Fatalf("apply: %v", err)
		}
		out = append(out, frames...)
	}
	return out
}

func handle(t *testing.T, n *Node, frame []byte) [][]byte {
	t.Helper()
	out, err := n.HandleMessage(frame)
	if err != nil {
		t.Fatalf("handle: %v", err)
	}
	return out
}

// TestNode_ASearchWaitsForWhatWasCommitted searches while two writes that the
// group committed are not applied yet. The read round confirms at once, because
// the group has one node, so only the wait for the applied state keeps the
// answer from missing the second write.
func TestNode_ASearchWaitsForWhatWasCommitted(t *testing.T) {
	const client = cluster.NodeID(50)
	n := laterNode(t)
	for _, put := range []ClientRequest{
		{Op: ReqUpsert, ReqID: 1, ID: 5, Vec: []float32{1, 0, 0}},
		{Op: ReqUpsert, ReqID: 2, ID: 7, Vec: []float32{0, 1, 0}},
	} {
		if out := handle(t, n, mustEncodeReq(t, client, 1, put)); len(out) != 0 {
			t.Fatalf("write %d was answered before it was applied: %d frames", put.ReqID, len(out))
		}
	}
	search := ClientRequest{Op: ReqSearch, ReqID: 3, K: 1, Vec: []float32{0, 1, 0}}
	if out := handle(t, n, mustEncodeReq(t, client, 1, search)); len(out) != 0 {
		t.Fatalf("the search was answered before the writes were applied: %+v", clientResponses(t, out, client))
	}
	if ctx, _ := n.LastConfirmedRead(); ctx == 0 {
		t.Fatal("the read round did not confirm, so this checks nothing")
	}
	got := clientResponses(t, applyAll(t, n), client)
	if len(got) != 3 || got[0].ReqID != 1 || got[1].ReqID != 2 || got[2].ReqID != 3 || got[2].Status != StatusOK {
		t.Fatalf("the answers are %+v, want the two writes and then the search", got)
	}
	if nb := got[2].Neighbors; len(nb) != 1 || nb[0].ID != 7 {
		t.Fatalf("the search found %+v, want the vector that was written last", nb)
	}
}

// TestNode_ASearchIsNotLeftBehindByWrites keeps committed entries waiting while a
// search can be answered. The answer has to come after one call, whatever is
// left to apply.
func TestNode_ASearchIsNotLeftBehindByWrites(t *testing.T) {
	const client = cluster.NodeID(50)
	n := laterNode(t)
	search := ClientRequest{Op: ReqSearch, ReqID: 1, K: 1, Vec: []float32{0, 1, 0}}
	if out := handle(t, n, mustEncodeReq(t, client, 1, search)); len(out) != 0 {
		t.Fatalf("answered inside the call: %d frames", len(out))
	}
	for i := uint64(2); i < 10; i++ {
		handle(t, n, mustEncodeReq(t, client, 1, ClientRequest{Op: ReqUpsert, ReqID: i, ID: i, Vec: []float32{0, 1, 0}}))
	}
	out, err := n.Apply()
	if err != nil {
		t.Fatalf("apply: %v", err)
	}
	if got := clientResponses(t, out, client); len(got) != 2 || got[0].ReqID != 2 || got[1].ReqID != 1 {
		t.Fatalf("one call answered %+v, want the first write and the search", got)
	}
	if !n.HasWork() {
		t.Fatal("the other writes were applied too, so this checks nothing")
	}
}

// TestNode_OpensWithNothingWaiting closes a node with committed entries that it
// did not apply, and opens it again. It has to come back with all of them
// applied, since nobody calls Apply before it is open.
func TestNode_OpensWithNothingWaiting(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	dir := t.TempDir()
	open := func() *Node {
		n, err := OpenNode(dir, 1, cfg, 3, testRNG(94), NodeOptions{ApplyLater: true})
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		return n
	}
	n := open()
	if !tickToLeader(t, n, 200) {
		t.Fatal("a group of one has no leader")
	}
	for i := uint64(1); i <= 5; i++ {
		if _, _, err := n.Upsert(i, []float32{float32(i), 1, 0}); err != nil {
			t.Fatalf("upsert: %v", err)
		}
	}
	if !n.HasWork() {
		t.Fatal("nothing waits, so this checks nothing")
	}
	if err := n.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	n = open()
	defer func() { _ = n.Close() }()
	got, err := n.Search([]float32{1, 1, 0}, 10)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if len(got) != 5 || n.HasWork() {
		t.Fatalf("after opening again it has %d of 5 vectors, and work left is %v", len(got), n.HasWork())
	}
}

// TestNode_ASnapshotReplacesWhatWasWaiting gives a follower a snapshot while
// committed entries wait to be applied. The image has them, so they go.
func TestNode_ASnapshotReplacesWhatWasWaiting(t *testing.T) {
	src := laterNode(t)
	entries := []raft.Entry{{Index: 1, Term: 1}}
	for i := uint64(1); i <= 6; i++ {
		vec := []float32{float32(i), 1, 0}
		if _, _, err := src.Upsert(i, vec); err != nil {
			t.Fatalf("upsert: %v", err)
		}
		entries = append(entries, raft.Entry{Index: i + 1, Term: 1, Data: encodeUpsert(i, vec)})
	}
	applyAll(t, src)
	image, err := src.buildImage()
	if err != nil {
		t.Fatalf("image: %v", err)
	}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	f, err := OpenNode(t.TempDir(), 2, cfg, 3, testRNG(92), NodeOptions{ApplyLater: true})
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer func() { _ = f.Close() }()
	handle(t, f, mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 1, To: 2, Term: 1, Entries: entries[:4], Commit: 4}))
	if len(f.unapplied) != 4 {
		t.Fatalf("%d entries wait, want 4", len(f.unapplied))
	}
	handle(t, f, mustEncodeMsg(t, raft.Message{Kind: raft.MsgSnap, From: 1, To: 2, Term: 1, LogIndex: 7, LogTerm: 1, Chunk: image, Done: true, Commit: 7}))
	applyAll(t, f)
	if f.appliedIndex != 7 || f.StateHash() != src.StateHash() {
		t.Fatalf("applied %d, want 7 with the state of the image", f.appliedIndex)
	}
}

// TestNode_ASnapshotAnswersTheWritesItCovers parks three writes on a leader that
// loses its place, and the next one sends it a snapshot that covers two. The
// clients of those two are told who leads, in the order of the writes, and the
// third goes on waiting for its position.
func TestNode_ASnapshotAnswersTheWritesItCovers(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	n, err := OpenNode(t.TempDir(), 1, cfg, 3, testRNG(94), NodeOptions{ApplyLater: true})
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer func() { _ = n.Close() }()
	term := craftLeader(t, n)
	image, err := n.buildImage()
	if err != nil {
		t.Fatalf("image: %v", err)
	}
	for req := uint64(1); req <= 3; req++ {
		out := handle(t, n, mustEncodeReq(t, clientID, 1, ClientRequest{Op: ReqUpsert, ReqID: req, ID: req, Vec: []float32{1, 0, 0}}))
		if got := clientResponses(t, out, clientID); len(got) != 0 {
			t.Fatalf("write %d was answered before anything committed: %+v", req, got)
		}
	}
	snap := raft.Message{Kind: raft.MsgSnap, From: 3, To: 1, Term: term + 1, LogIndex: n.LastIndex() - 1, LogTerm: term + 1, Chunk: image, Done: true}
	got := clientResponses(t, handle(t, n, mustEncodeMsg(t, snap)), clientID)
	if len(got) != 2 || got[0].ReqID != 1 || got[1].ReqID != 2 {
		t.Fatalf("answers = %+v, want one for each of the first two writes", got)
	}
	for _, resp := range got {
		if resp.Status != StatusNotLeader || resp.Leader != 3 {
			t.Fatalf("write %d was answered with %+v, want the new leader", resp.ReqID, resp)
		}
	}
	if len(n.pendingWrites) != 1 {
		t.Fatalf("%d writes go on waiting, want the third alone", len(n.pendingWrites))
	}
}

// TestHost_HeartbeatsGoOutBeforeEverythingIsApplied commits many entries with one
// message on a leader. Its heartbeats have to leave while the entries wait, or
// the other nodes would elect another leader.
func TestHost_HeartbeatsGoOutBeforeEverythingIsApplied(t *testing.T) {
	const writes = 200
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	net := cluster.NewSimNet(8, cluster.SimConfig{MinLatency: 1, MaxLatency: 1})
	defer net.Close()
	hosts := map[cluster.NodeID]*Host{}
	for _, id := range ids {
		node, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+93), NodeOptions{ApplyLater: true})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			tr, terr := net.Endpoint(id, h)
			if terr != nil {
				t.Fatalf("endpoint %d: %v", id, terr)
			}
			return tr
		})
		if err != nil {
			t.Fatalf("host %d: %v", id, err)
		}
		hosts[id] = host
		defer func() { _ = host.Close() }()
	}
	lead := driveHostsUntilLeader(t, net, hosts, ids, 400)
	driveHosts(t, net, hosts, ids, 20)
	for i := 1; i <= writes; i++ {
		if _, err := hosts[lead].Upsert(uint64(i), []float32{float32(i), 1, 0}); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
	// Nothing is applied in these ticks, and they are many election timeouts.
	driveHosts(t, net, hosts, ids, 200)
	if got := hosts[lead].Role(); got != raft.RoleLeader {
		t.Fatalf("node %d is a %v, want the leader it was", lead, got)
	}
	if left := len(hosts[lead].node.unapplied); left < writes {
		t.Fatalf("%d entries wait on the leader, want at least %d", left, writes)
	}
	for _, id := range ids {
		for more := true; more; {
			var err error
			if more, err = hosts[id].Apply(); err != nil {
				t.Fatalf("apply on %d: %v", id, err)
			}
		}
	}
	if !hostsConverged(hosts, ids) {
		t.Fatal("the three nodes differ once everything is applied")
	}
}

// TestHost_ApplyUntilFollowsTheWork runs ApplyUntil as a process does, in a
// goroutine, and stops it.
func TestHost_ApplyUntilFollowsTheWork(t *testing.T) {
	net := cluster.NewSimNet(9, cluster.DefaultSimConfig())
	defer net.Close()
	host, err := NewHost(laterNode(t), func(h cluster.Handler) cluster.Transport {
		tr, terr := net.Endpoint(1, h)
		if terr != nil {
			t.Fatalf("endpoint: %v", terr)
		}
		return tr
	})
	if err != nil {
		t.Fatalf("host: %v", err)
	}
	stop, done := make(chan struct{}), make(chan error, 1)
	go func() { done <- host.ApplyUntil(stop) }()
	for i := uint64(1); i <= 20; i++ {
		if _, err := host.Upsert(i, []float32{float32(i), 1, 0}); err != nil {
			t.Fatalf("upsert: %v", err)
		}
	}
	deadline := time.Now().Add(20 * time.Second)
	for {
		got, err := host.Search([]float32{1, 1, 0}, 100)
		if err != nil {
			t.Fatalf("search: %v", err)
		}
		if len(got) == 20 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d of 20 writes applied in 20 seconds", len(got))
		}
		time.Sleep(time.Millisecond)
	}
	close(stop)
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("it ended with %v", err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("it did not stop")
	}

	// It also stops with work left, or a process with much to apply would not
	// end when it is told to. It can see the work or the stop first, so this
	// asks several times.
	for i := uint64(1); i <= 10; i++ {
		if _, err := host.Delete(i); err != nil {
			t.Fatalf("delete: %v", err)
		}
		if err := host.ApplyUntil(stop); err != nil {
			t.Fatalf("it ended with %v", err)
		}
		if !host.node.HasWork() {
			t.Fatal("it applied everything after it was told to stop")
		}
	}
}
