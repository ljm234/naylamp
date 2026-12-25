package raft

import (
	"errors"
	"reflect"
	"testing"

	"naylamp/engine/cluster"
)

// makeReadLeader elects node 1 of a three node cluster by answering its
// pre-vote round and granting the real vote, leaving the no-op of its term
// appended but not yet committed.
func makeReadLeader(t *testing.T, seed uint64) *Raft {
	t.Helper()
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(seed), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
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
	return r
}

func TestRead_LeaderConfirmsWithQuorum(t *testing.T) {
	r := makeReadLeader(t, 61)

	// Before the no-op of this term commits, reads are refused retryably.
	if _, _, err := r.RequestRead(); !errors.Is(err, ErrNotReady) {
		t.Fatalf("read before term commit accepted: %v", err)
	}
	r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: r.Term(), Granted: true, LastIndex: r.LastIndex()})

	seq, rd, err := r.RequestRead()
	if err != nil {
		t.Fatalf("request read: %v", err)
	}
	if len(rd.ReadStates) != 0 {
		t.Fatalf("read confirmed without a round: %+v", rd.ReadStates)
	}
	carrying := 0
	for _, m := range rd.Msgs {
		if m.Kind == MsgApp && m.ReadCtx == seq {
			carrying++
		}
	}
	if carrying != 2 {
		t.Fatalf("read context on %d appends, want 2", carrying)
	}

	// One follower's answer completes the majority (leader plus one of three).
	rd2 := r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: r.Term(), Granted: true, LastIndex: r.LastIndex(), ReadCtx: seq})
	if len(rd2.ReadStates) != 1 || rd2.ReadStates[0].Ctx != seq || rd2.ReadStates[0].Index != r.LastIndex() {
		t.Fatalf("read not confirmed correctly: %+v", rd2.ReadStates)
	}
	// A duplicate answer must not deliver the read twice.
	rd3 := r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: r.Term(), Granted: true, LastIndex: r.LastIndex(), ReadCtx: seq})
	if len(rd3.ReadStates) != 0 {
		t.Fatalf("read delivered twice: %+v", rd3.ReadStates)
	}
	// A follower refuses reads outright.
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	f, _ := New(2, cfg, testRNG(62), DefaultOptions())
	if _, _, err := f.RequestRead(); !errors.Is(err, ErrNotLeader) {
		t.Fatalf("follower served a read: %v", err)
	}
}

func TestRead_FollowerEchoesContext(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	f, err := New(2, cfg, testRNG(63), DefaultOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	// A granted heartbeat echoes the context.
	rd := f.Step(Message{Kind: MsgApp, From: 1, To: 2, Term: 1, LogIndex: 0, LogTerm: 0, ReadCtx: 7})
	if len(rd.Msgs) != 1 || !rd.Msgs[0].Granted || rd.Msgs[0].ReadCtx != 7 {
		t.Fatalf("granted echo wrong: %+v", rd.Msgs)
	}
	// A rejected append still echoes it: the answer proves recognition.
	rd = f.Step(Message{Kind: MsgApp, From: 1, To: 2, Term: 1, LogIndex: 9, LogTerm: 1, ReadCtx: 9})
	if len(rd.Msgs) != 1 || rd.Msgs[0].Granted || rd.Msgs[0].ReadCtx != 9 {
		t.Fatalf("rejection echo wrong: %+v", rd.Msgs)
	}
}

func TestRead_DepositionDropsPendingReads(t *testing.T) {
	r := makeReadLeader(t, 64)
	r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: r.Term(), Granted: true, LastIndex: r.LastIndex()})
	oldTerm := r.Term()
	seq, _, err := r.RequestRead()
	if err != nil {
		t.Fatalf("request read: %v", err)
	}
	// A higher term deposes the leader before the round completes.
	r.Step(Message{Kind: MsgApp, From: 3, To: 1, Term: oldTerm + 1})
	if r.Role() != RoleFollower {
		t.Fatalf("higher term did not depose")
	}
	// The stale answer arrives afterwards: it must confirm nothing.
	rd := r.Step(Message{Kind: MsgAppResp, From: 2, To: 1, Term: oldTerm, Granted: true, ReadCtx: seq})
	if len(rd.ReadStates) != 0 {
		t.Fatalf("read confirmed after deposition: %+v", rd.ReadStates)
	}
	if _, _, err := r.RequestRead(); !errors.Is(err, ErrNotLeader) {
		t.Fatalf("deposed leader served a read: %v", err)
	}
}

// readContexts returns the read context of each append to a follower.
func readContexts(rd Ready, to cluster.NodeID) []uint64 {
	var out []uint64
	for _, m := range messagesTo(rd, to) {
		if m.Kind == MsgApp {
			out = append(out, m.ReadCtx)
		}
	}
	return out
}

// TestRead_IsOfferedUntilConfirmed loses the messages of a read round. Every
// append after them carries the context, with entries or without, until a
// majority answers, and none does afterwards.
func TestRead_IsOfferedUntilConfirmed(t *testing.T) {
	r := makeReadLeader(t, 65)
	r.Step(accepted(r, r.LastIndex()))
	seq, _, err := r.RequestRead() // its messages are lost
	if err != nil {
		t.Fatalf("request read: %v", err)
	}
	beats := 0
	for i := 0; i < 4*r.opts.HeartbeatTicks; i++ {
		for _, ctx := range readContexts(r.Tick(), 2) {
			beats++
			if ctx != seq {
				t.Fatalf("a heartbeat carries the context %d, want %d", ctx, seq)
			}
		}
	}
	_, rd, err := r.Propose([]byte("w"))
	if err != nil || len(dataTo(rd, 2)) != 1 || dataTo(rd, 2)[0].ReadCtx != seq || beats == 0 {
		t.Fatalf("after %d heartbeats, a write sent %+v, %v", beats, rd.Msgs, err)
	}
	answer := accepted(r, r.LastIndex())
	answer.ReadCtx = seq
	if rd = r.Step(answer); len(rd.ReadStates) != 1 || rd.ReadStates[0].Ctx != seq {
		t.Fatalf("the answer confirmed %+v, want the read %d", rd.ReadStates, seq)
	}
	for i := 0; i < 2*r.opts.HeartbeatTicks; i++ {
		for _, ctx := range readContexts(r.Tick(), 2) {
			if ctx != 0 {
				t.Fatalf("a heartbeat still carries the context %d", ctx)
			}
		}
	}
}

// TestRead_AnAnswerConfirmsTheReadsBefore registers three reads. The answer to
// the second confirms the first two, in order and with the index each one had,
// and not the third.
func TestRead_AnAnswerConfirmsTheReadsBefore(t *testing.T) {
	r := makeReadLeader(t, 66)
	r.Step(accepted(r, r.LastIndex()))
	var want []ReadState
	for i := 0; i < 3; i++ {
		seq, rd, err := r.RequestRead()
		if err != nil {
			t.Fatalf("request read %d: %v", i, err)
		}
		if got := readContexts(rd, 2); len(got) != 1 || got[0] != seq {
			t.Fatalf("read %d was offered as %v", seq, got)
		}
		want = append(want, ReadState{Ctx: seq, Index: r.hs.Commit})
		if _, _, err := r.Propose([]byte("w")); err != nil {
			t.Fatalf("propose: %v", err)
		}
		r.Step(accepted(r, r.LastIndex()))
	}
	if want[0].Index == want[2].Index {
		t.Fatal("the three reads have the same index, so this checks less than it says")
	}
	answer := accepted(r, r.LastIndex())
	for _, step := range []struct {
		ctx  uint64
		want []ReadState
	}{{want[1].Ctx, want[:2]}, {want[0].Ctx, nil}, {want[2].Ctx, want[2:]}} {
		answer.ReadCtx = step.ctx
		if got := r.Step(answer).ReadStates; !reflect.DeepEqual(got, step.want) {
			t.Fatalf("the answer to %d confirmed %+v, want %+v", step.ctx, got, step.want)
		}
	}
}

// TestRead_NeedsAMajority counts answers in a group of five, where one follower
// is not enough however many times it answers.
func TestRead_NeedsAMajority(t *testing.T) {
	r := makeFiveNodeLeader(t, 67)
	for _, from := range []cluster.NodeID{2, 3} {
		r.Step(Message{Kind: MsgAppResp, From: from, To: r.ID(), Term: r.Term(), Granted: true, LastIndex: r.LastIndex()})
	}
	seq, _, err := r.RequestRead()
	if err != nil {
		t.Fatalf("request read: %v", err)
	}
	for i, from := range []cluster.NodeID{2, 2, 3} {
		rd := r.Step(Message{Kind: MsgAppResp, From: from, To: r.ID(), Term: r.Term(), Granted: true, LastIndex: r.LastIndex(), ReadCtx: seq})
		if confirmed := len(rd.ReadStates) > 0; confirmed != (i == 2) {
			t.Fatalf("after %d answers from %d, confirmed is %v", i+1, from, confirmed)
		}
	}
}
