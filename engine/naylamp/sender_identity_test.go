package naylamp

import (
	"errors"
	"slices"
	"strings"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/persist"
	"naylamp/engine/raft"
)

// oneHost builds a single Host of the cluster {1,2,3} on a SimNet and hands back
// the handler the transport would call, so a test can deliver a frame under any
// authenticated identity it chooses. That is the whole point of capturing it:
// through a real endpoint the fabric supplies the sender's own id and the two
// can never disagree, which is exactly the property under test and therefore
// exactly what a test has to be able to break.
//
// The peers are absent rather than silent. Whatever the Host emits goes into the
// fabric and finds no receiver, so what this node does is decided entirely by
// what the test delivers, with no second party to introduce timing of its own.
func oneHost(t *testing.T, seed uint64) (*Host, cluster.Handler) {
	t.Helper()
	return oneHostIn(t, t.TempDir(), seed)
}

// oneHostIn is oneHost with its data in a folder that the test chooses.
func oneHostIn(t *testing.T, dir string, seed uint64) (*Host, cluster.Handler) {
	t.Helper()
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	fabric := cluster.NewSimNet(seed, cluster.DefaultSimConfig())
	t.Cleanup(fabric.Close)

	node, err := OpenNode(dir, 1, cfg, 3, testRNG(seed), NodeOptions{})
	if err != nil {
		t.Fatalf("open node 1: %v", err)
	}
	var captured cluster.Handler
	host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
		captured = h
		tr, terr := fabric.Endpoint(1, h)
		if terr != nil {
			t.Fatalf("endpoint 1: %v", terr)
		}
		return tr
	})
	if err != nil {
		t.Fatalf("host 1: %v", err)
	}
	t.Cleanup(func() { _ = host.Close() })
	return host, captured
}

// TestHost_AcceptsAFrameFromTheSenderItAuthenticatedAs is the positive arm, and
// it runs first in this file on purpose. Every other test here asserts that
// something did not happen, and a check that refused every frame in the tree
// would satisfy all of them at once. This one is what makes that impossible: it
// requires an honest frame to still land and still be acted on.
func TestHost_AcceptsAFrameFromTheSenderItAuthenticatedAs(t *testing.T) {
	host, deliver := oneHost(t, 41)

	// Node 2 speaks as node 2. An append above our term is adopted and its
	// sender recognized as leader, so acting on it is directly observable.
	deliver(2, mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 2, To: 1, Term: 5}))

	if got := host.Consensus().Leader; got != 2 {
		t.Fatalf("an honest frame was not acted on: leader = %d, want 2", got)
	}
	if got := host.Consensus().Term; got != 5 {
		t.Fatalf("an honest frame did not carry its term: term = %d, want 5", got)
	}
	if n := host.Refused().N; n != 0 {
		t.Fatalf("an honest frame was refused: rejected = %d, want 0", n)
	}
	if err := host.Err(); err != nil {
		t.Fatalf("an honest frame poisoned the host: %v", err)
	}
}

// TestHost_RefusesAFrameThatNamesAnotherSender is the negative twin of the case
// above, and the pair is the argument. The frame is byte for byte the one that
// just worked; the only thing that changes is who delivers it. Node 3 sends it
// while the envelope says node 2.
//
// Both ids are members, so membership cannot be what turns it away, and the term
// is high enough that acting on it would move two observable things. The
// identity comparison is the only thing left that can refuse it.
//
// The last assertion is needed. Any principal the cluster CA signed reaches
// this handler, so if a refusal poisoned the Host, this very frame could stop
// any node in the cluster.
func TestHost_RefusesAFrameThatNamesAnotherSender(t *testing.T) {
	host, deliver := oneHost(t, 41)

	deliver(3, mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 2, To: 1, Term: 5}))

	if got := host.Consensus().Leader; got != cluster.None {
		t.Fatalf("a forged sender was recognized as leader %d", got)
	}
	if got := host.Consensus().Term; got != 0 {
		t.Fatalf("a forged sender moved the term to %d", got)
	}
	if n := host.Refused().N; n != 1 {
		t.Fatalf("rejected = %d, want exactly 1", n)
	}
	if err := host.Err(); err != nil {
		t.Fatalf("a refused frame poisoned the host, which would make this frame a remote kill switch: %v", err)
	}
}

// leaderHost drives node 1 into office the only way still open, by having node 2
// grant both rounds honestly under its own name, and leaves the term's no-op
// committed so the leader is ready to replicate. Quorum of three is two, so node
// 1 and node 2 are an election between them.
func leaderHost(t *testing.T, seed uint64) (*Host, cluster.Handler) {
	t.Helper()
	host, deliver := oneHost(t, seed)

	for i := 0; i < 500 && host.Consensus().Role != raft.RoleLeader; i++ {
		if terr := host.Tick(); terr != nil {
			t.Fatalf("tick: %v", terr)
		}
		// The pre-vote round arms on a tick and campaigns for the term above
		// this one; the real vote is answered at the term the campaign reached.
		deliver(2, mustEncodeMsg(t, raft.Message{
			Kind: raft.MsgPreVoteResp, From: 2, To: 1, Term: host.Consensus().Term + 1, Granted: true,
		}))
		deliver(2, mustEncodeMsg(t, raft.Message{
			Kind: raft.MsgVoteResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true,
		}))
	}
	if host.Consensus().Role != raft.RoleLeader {
		t.Fatalf("node 1 never took office, so nothing below is testable")
	}

	// Commit the term's no-op with an honest ack, which is what a leader needs
	// before it can serve a read or commit anything of its own.
	deliver(2, mustEncodeMsg(t, raft.Message{
		Kind: raft.MsgAppResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true, LastIndex: host.LastIndex(),
	}))
	return host, deliver
}

// TestHost_ForgedAckDoesNotCommitWithoutAQuorum checks the consequence of a
// forged ack. A leader writes matchIndex under the id the frame declares and
// counts a majority out of those entries, so without the check one frame that
// claims to be a follower would commit an entry no follower received. If the
// leader then failed, a write it had acknowledged would be gone.
//
// The two arms share everything but the sender. The forged ack is delivered by
// node 3 under node 2's name and must not move the applied state; the honest one
// that follows is the same ack from node 2 itself and must.
func TestHost_ForgedAckDoesNotCommitWithoutAQuorum(t *testing.T) {
	host, deliver := leaderHost(t, 47)

	idx, err := host.Upsert(1, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	before := host.StateHash()

	// Node 3 answers under node 2's name, claiming to hold the write.
	deliver(3, mustEncodeMsg(t, raft.Message{
		Kind: raft.MsgAppResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true, LastIndex: idx,
	}))
	if err := host.Err(); err != nil {
		t.Fatalf("the forged ack poisoned the host: %v", err)
	}
	if host.StateHash() != before {
		t.Fatalf("a forged ack committed and applied entry %d, which no follower ever stored", idx)
	}
	if n := host.Refused().N; n != 1 {
		t.Fatalf("rejected = %d, want exactly 1", n)
	}

	// The same ack from the node that really is node 2 has to work.
	deliver(2, mustEncodeMsg(t, raft.Message{
		Kind: raft.MsgAppResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true, LastIndex: idx,
	}))
	if host.StateHash() == before {
		t.Fatalf("an honest ack did not commit entry %d", idx)
	}
}

// TestHost_ForgedAckDoesNotConfirmALinearizableRead is the same check for a
// read round. A read index is confirmed by counting answers in a map keyed by
// the id the frame declares, so without the check one forged ack would complete
// the round that proves the leader still leads, and a leader cut off from its
// followers would serve a read.
func TestHost_ForgedAckDoesNotConfirmALinearizableRead(t *testing.T) {
	host, deliver := leaderHost(t, 53)

	ctx, err := host.BeginRead()
	if err != nil {
		t.Fatalf("begin read: %v", err)
	}
	if host.ReadServable(ctx) {
		t.Fatalf("read %d was servable before any answer arrived", ctx)
	}

	deliver(3, mustEncodeMsg(t, raft.Message{
		Kind: raft.MsgAppResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true,
		LastIndex: host.LastIndex(), ReadCtx: ctx,
	}))
	if err := host.Err(); err != nil {
		t.Fatalf("the forged ack poisoned the host: %v", err)
	}
	if host.ReadServable(ctx) {
		t.Fatalf("a forged ack confirmed read round %d, so the leader would serve it having heard from nobody", ctx)
	}
	if n := host.Refused().N; n != 1 {
		t.Fatalf("rejected = %d, want exactly 1", n)
	}

	deliver(2, mustEncodeMsg(t, raft.Message{
		Kind: raft.MsgAppResp, From: 2, To: 1, Term: host.Consensus().Term, Granted: true,
		LastIndex: host.LastIndex(), ReadCtx: ctx,
	}))
	if !host.ReadServable(ctx) {
		t.Fatalf("an honest ack did not confirm read round %d", ctx)
	}
}

// mustFrame frames a payload of any kind.
func mustFrame(t *testing.T, from, to cluster.NodeID, kind cluster.Kind, payload []byte) []byte {
	t.Helper()
	frame, err := cluster.EncodeMessage(cluster.Envelope{From: from, To: to, Kind: kind, Payload: payload})
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	return frame
}

// refusedOnce checks that a frame was refused, from whom and why, and that it is
// the only one since before.
func refusedOnce(t *testing.T, before, after Refused, from cluster.NodeID, why string) {
	t.Helper()
	if after.N != before.N+1 {
		t.Fatalf("%d frames were refused, want one", after.N-before.N)
	}
	if after.From != from || !strings.Contains(after.Why.Error(), why) {
		t.Fatalf("refused a frame of node %d: %v; want one of node %d, with %q", after.From, after.Why, from, why)
	}
}

// TestHost_WhatOthersSendDoesNotStopANode sends a node one frame of each class
// that it cannot use, from the client and from a member. Each one is refused and
// none stops the node, or anybody with a certificate of the cluster could stop
// every node with one frame. The honest frame at the end shows that it still
// does its work.
func TestHost_WhatOthersSendDoesNotStopANode(t *testing.T) {
	host, deliver := oneHost(t, 59)
	strangers := mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: routerID, To: 1, Term: 9})
	cut := mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 2, To: 1, Term: 9})
	for _, c := range []struct {
		name  string
		from  cluster.NodeID
		frame []byte
		why   string
	}{
		{"nothing", routerID, nil, "EOF"},
		{"no frame at all", routerID, []byte("hello"), persist.ErrShortBlock.Error()},
		{"a frame that is cut", 2, cut[:len(cut)-1], persist.ErrShortBlock.Error()},
		{"a frame and one more byte", 2, append(slices.Clone(cut), 0), "1 trailing bytes"},
		{"another sender", 3, cut, "it signs as node 2"},
		{"consensus traffic that does not parse, of the client", routerID, mustFrame(t, routerID, 1, raft.EnvelopeKind, []byte{1}), raft.ErrMalformedMessage.Error()},
		{"consensus traffic that does not parse, of a member", 2, mustFrame(t, 2, 1, raft.EnvelopeKind, []byte{1}), raft.ErrMalformedMessage.Error()},
		{"consensus traffic of the client", routerID, strangers, "not in the group of this node"},
		{"consensus traffic for another node", 2, mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 2, To: 3, Term: 9}), "or its message is for another one"},
		{"a request with no id to answer", routerID, mustFrame(t, routerID, 1, ClientKind, []byte{1}), ErrMalformedClientMessage.Error()},
		{"a response", 2, mustFrame(t, 2, 1, ClientRespKind, nil), "no frame of kind"},
		{"a kind that nobody knows", 2, mustFrame(t, 2, 1, 999, nil), "no frame of kind 999"},
	} {
		t.Run(c.name, func(t *testing.T) {
			before, state := host.Refused(), host.Consensus()
			deliver(c.from, c.frame)
			if err := host.Err(); err != nil {
				t.Fatalf("one frame stopped the node: %v", err)
			}
			refusedOnce(t, before, host.Refused(), c.from, c.why)
			if got := host.Consensus(); got != state {
				t.Fatalf("the node went from %+v to %+v", state, got)
			}
		})
	}
	if terr := host.Tick(); terr != nil {
		t.Fatalf("the node stopped working: %v", terr)
	}
	before := host.Refused().N
	deliver(2, mustEncodeMsg(t, raft.Message{Kind: raft.MsgApp, From: 2, To: 1, Term: 5}))
	if got := host.Consensus().Leader; got != 2 {
		t.Fatalf("the node no longer acts on consensus traffic: leader = %d, want 2", got)
	}
	if n := host.Refused().N; n != before {
		t.Fatalf("an honest frame was refused: %v", host.Refused().Why)
	}
}

// TestHost_KeepsNothingThatItCannotRead plays a leader whose command and whose
// snapshot this node cannot read, like one of a later version. The entry is
// refused. The snapshot stops the node, which cannot go on without it. Neither is
// on its disk, so it starts again and has what it had.
func TestHost_KeepsNothingThatItCannotRead(t *testing.T) {
	dir := t.TempDir()
	host, deliver := oneHostIn(t, dir, 53)
	from2 := func(m raft.Message) {
		m.From, m.To, m.Term = 2, 1, 9
		deliver(2, mustEncodeMsg(t, m))
	}
	holds := func(h *Host, what string) {
		t.Helper()
		if _, err := h.node.store.Get(7); err != nil || h.node.LastIndex() != 1 || h.Err() != nil {
			t.Fatalf("%s: vector 7: %v; the log ends at %d, and the host has %v", what, err, h.node.LastIndex(), h.Err())
		}
	}

	from2(raft.Message{Kind: raft.MsgApp, Commit: 1, Entries: []raft.Entry{{Index: 1, Term: 9, Data: encodeUpsert(7, []float32{1, 0, 0})}}})
	holds(host, "after an entry that it can read")
	before := host.Refused()
	from2(raft.Message{Kind: raft.MsgApp, LogIndex: 1, LogTerm: 9, Commit: 2, Entries: []raft.Entry{{Index: 2, Term: 9, Data: []byte("x")}}})
	refusedOnce(t, before, host.Refused(), 2, "entry 2: naylamp: malformed replicated command: 1 bytes")
	holds(host, "after one that it cannot")

	from2(raft.Message{Kind: raft.MsgSnap, LogIndex: 5, LogTerm: 9, Chunk: []byte("state"), Done: true})
	if !errors.Is(host.Err(), ErrMalformedImage) {
		t.Fatalf("a snapshot that it cannot read leaves the host with %v", host.Err())
	}
	_ = host.Close()
	again, _ := oneHostIn(t, dir, 54)
	holds(again, "after it starts again")
}

// TestRouterHost_RefusesAResponseThatNamesAnotherSender is the client half, and
// what it protects is a rule that was never authentication in the first place.
// A router accepts a response only from the node its live attempt was aimed at,
// which drops a superseded replica answering late. But the rule compares the
// name written on the frame, so anyone who knew which node was being asked could
// write that name and resolve an operation they never served, handing the caller
// a result no replica ever produced. Binding the field is what makes naming the
// target require being the target.
//
// The request id is taken from the frame the router actually sent rather than
// guessed, so the forged answer is the one the attempt is genuinely waiting on
// and the refusal cannot be an accident of correlation.
func TestRouterHost_RefusesAResponseThatNamesAnotherSender(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{cfg}})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	fabric := cluster.NewSimNet(73, cluster.DefaultSimConfig())
	t.Cleanup(fabric.Close)

	// The replicas only record. What matters is which one was asked and under
	// what request id, so the answer below can be the one being waited for.
	asked := make(chan []byte, 8)
	for _, n := range cfg.Nodes {
		if _, terr := fabric.Endpoint(n.ID, func(_ cluster.NodeID, data []byte) {
			asked <- append([]byte(nil), data...)
		}); terr != nil {
			t.Fatalf("endpoint %d: %v", n.ID, terr)
		}
	}

	var deliver cluster.Handler
	rh, err := NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		deliver = h
		tr, terr := fabric.Endpoint(routerID, h)
		if terr != nil {
			t.Fatalf("router endpoint: %v", terr)
		}
		return tr
	})
	if err != nil {
		t.Fatalf("router host: %v", err)
	}
	t.Cleanup(func() { _ = rh.Close() })

	op, err := rh.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	fabric.RunTicks(50)

	var frame []byte
	select {
	case frame = <-asked:
	default:
		t.Fatalf("the router never reached a replica, so nothing below is testable")
	}
	target, reqID := decodeReq(t, frame)

	impostor := cluster.NodeID(2)
	if target == impostor {
		impostor = 3
	}
	answer := mustEncodeRespFrom(t, target, ClientResponse{ReqID: reqID, Status: StatusOK, Index: 5})

	// The impostor sends the target's answer. Same bytes the target would send.
	deliver(impostor, answer)
	if _, ok := rh.Result(op); ok {
		t.Fatalf("an operation was resolved by node %d wearing node %d's name", impostor, target)
	}
	if n := rh.Refused().N; n != 1 {
		t.Fatalf("rejected = %d, want exactly 1", n)
	}
	if err := rh.Err(); err != nil {
		t.Fatalf("a refused frame poisoned the router host: %v", err)
	}

	// The target's own answer has to resolve it.
	deliver(target, answer)
	if _, ok := rh.Result(op); !ok {
		t.Fatalf("the target's own answer did not resolve the operation")
	}
}

// TestRouterHost_WhatOthersSendDoesNotStopAClient is the same of a client that
// waits for an answer. The last two come from the replica that was asked, with
// the id of the request, and answer something else. The attempt stays, and the
// right answer still counts.
func TestRouterHost_WhatOthersSendDoesNotStopAClient(t *testing.T) {
	asked := make(chan []byte, 8)
	fabric := cluster.NewSimNet(79, cluster.DefaultSimConfig())
	t.Cleanup(fabric.Close)
	if _, err := fabric.Endpoint(1, func(_ cluster.NodeID, data []byte) { asked <- slices.Clone(data) }); err != nil {
		t.Fatalf("endpoint: %v", err)
	}
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}}}}})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	var deliver cluster.Handler
	rh, err := NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		deliver = h
		tr, terr := fabric.Endpoint(routerID, h)
		if terr != nil {
			t.Fatalf("router endpoint: %v", terr)
		}
		return tr
	})
	if err != nil {
		t.Fatalf("router host: %v", err)
	}
	t.Cleanup(func() { _ = rh.Close() })
	start := func(op uint64, serr error) (uint64, uint64) {
		t.Helper()
		if serr != nil {
			t.Fatalf("start: %v", serr)
		}
		fabric.RunTicks(50)
		_, reqID := decodeReq(t, <-asked)
		return op, reqID
	}
	write, writeReq := start(rh.Upsert(7, []float32{1, 0, 0}))
	search, searchReq := start(rh.Search([]float32{1, 0, 0}, 3))

	for _, c := range []struct {
		name  string
		from  cluster.NodeID
		frame []byte
		why   string
	}{
		{"no frame at all", 91, []byte("hello"), persist.ErrShortBlock.Error()},
		{"another sender", 91, mustEncodeRespFrom(t, 1, ClientResponse{ReqID: writeReq, Status: StatusOK, Index: 5}), "it signs as node 1"},
		{"a request", 91, mustFrame(t, 91, routerID, ClientKind, nil), "no frame of kind"},
		{"a response that does not parse", 1, mustFrame(t, 1, routerID, ClientRespKind, []byte{1}), ErrMalformedClientMessage.Error()},
		{"an OK to the write with no index", 1, mustEncodeRespFrom(t, 1, ClientResponse{ReqID: writeReq, Status: StatusOK}), "an OK with index 0"},
		{"an OK to the search with an index", 1, mustEncodeRespFrom(t, 1, ClientResponse{ReqID: searchReq, Status: StatusOK, Index: 5}), "an OK with index 5"},
	} {
		t.Run(c.name, func(t *testing.T) {
			before := rh.Refused()
			deliver(c.from, c.frame)
			if rerr := rh.Err(); rerr != nil {
				t.Fatalf("one frame stopped the client: %v", rerr)
			}
			refusedOnce(t, before, rh.Refused(), c.from, c.why)
		})
	}

	deliver(1, mustEncodeRespFrom(t, 1, ClientResponse{ReqID: writeReq, Status: StatusOK, Index: 5}))
	deliver(1, mustEncodeRespFrom(t, 1, ClientResponse{ReqID: searchReq, Status: StatusOK}))
	if res, ok := rh.Result(write); !ok || res.Status != StatusOK || res.Index != 5 {
		t.Fatalf("the write ends with %+v, %t", res, ok)
	}
	if res, ok := rh.Result(search); !ok || res.Status != StatusOK {
		t.Fatalf("the search ends with %+v, %t", res, ok)
	}
}
