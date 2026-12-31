package raft

import (
	"maps"
	"slices"
	"strings"
	"testing"

	"naylamp/engine/cluster"
)

// This file is the deterministic unit net for the service-health signal: a
// leader that goes mute toward clients that hear a peer steps down on its own,
// and the cases below exercise that mechanism and its guards. They drive the
// pure core directly, feeding a peer's MsgAppResp with the bit that says that a
// client does not hear the leader, and calling NoteHeard for the clients that
// do, so the ticks are counted with no fabric in the way.

// serviceHealthOptions is DefaultOptions with the signal on and CheckQuorum
// off, so a step-down in these cases can only be this signal, never quorum
// loss.
func serviceHealthOptions() Options {
	opts := DefaultOptions()
	opts.ServiceHealth = true
	return opts
}

// driveToLeader brings a fresh node to office through a real pre-vote and vote
// round, so becomeLeader runs and its state is seeded exactly as in production.
func driveToLeader(t *testing.T, r *Raft) {
	t.Helper()
	for i := 0; i < 200 && r.prevotes == nil; i++ {
		r.Tick()
	}
	if r.prevotes == nil {
		t.Fatalf("node never entered a pre-vote round")
	}
	r.Step(Message{Kind: MsgPreVoteResp, From: 2, To: r.id, Term: r.Term() + 1, Granted: true})
	r.Step(Message{Kind: MsgVoteResp, From: 2, To: r.id, Term: r.Term(), Granted: true})
	if r.Role() != RoleLeader {
		t.Fatalf("node did not take office: role=%v", r.Role())
	}
}

// unheard feeds the leader one MsgAppResp from peer 2, at its term, that says
// that a client does not hear it.
func unheard(r *Raft) {
	r.Step(Message{Kind: MsgAppResp, From: 2, To: r.id, Term: r.Term(), Granted: true, LastIndex: r.LastIndex(), Unheard: true})
}

// TestRaft_ServiceHealth_MuteLeaderCedes is the baseline: a leader that no
// client hears, as a peer goes on saying, steps down by itself at the same term
// with its vote preserved and no known leader, and the ceding tick emits
// nothing so no late heartbeat re-pins a follower's lease.
func TestRaft_ServiceHealth_MuteLeaderCedes(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(1), serviceHealthOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	driveToLeader(t, r)
	et := r.opts.ElectionTicks
	termBefore := r.Term()
	voteBefore := r.hs.Vote

	ceded := false
	for i := 0; i <= heardTimeouts*et && !ceded; i++ {
		unheard(r)
		rd := r.Tick()
		if r.Role() != RoleLeader {
			ceded = true
			if len(rd.Msgs) != 0 {
				t.Fatalf("the ceding tick emitted %d messages, want none", len(rd.Msgs))
			}
		}
	}
	if !ceded {
		t.Fatalf("mute leader never ceded within %d ticks", heardTimeouts*et)
	}
	if r.Term() != termBefore {
		t.Fatalf("term inflated on cede: %d -> %d", termBefore, r.Term())
	}
	if r.hs.Vote != voteBefore {
		t.Fatalf("vote not preserved on cede: %d -> %d", voteBefore, r.hs.Vote)
	}
	if r.Leader() != cluster.None {
		t.Fatalf("cede left a known leader: %d", r.Leader())
	}
}

// TestRaft_SaysWhyItLostTheLead has a leader with both of its own checks on
// lose the lead in each of the three ways. It has to name that one, and none
// when it leads again.
func TestRaft_SaysWhyItLostTheLead(t *testing.T) {
	opts := serviceHealthOptions()
	opts.CheckQuorum = true
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	for _, tc := range []struct {
		why  string
		tick func(r *Raft)
	}{
		{"quorum", func(r *Raft) { r.Tick() }},
		{"client", func(r *Raft) { unheard(r); r.Tick() }},
		{"term", func(r *Raft) { r.Step(Message{Kind: MsgApp, From: 2, To: r.id, Term: r.Term() + 1}) }},
	} {
		r, err := New(1, cfg, testRNG(1), opts)
		if err != nil {
			t.Fatalf("new: %v", err)
		}
		for range 2 {
			driveToLeader(t, r)
			if got := r.Lost().String(); got != "nothing" {
				t.Fatalf("it leads, and says that it lost the lead for %s", got)
			}
			for i := 0; i < 6*opts.ElectionTicks && r.Role() == RoleLeader; i++ {
				tc.tick(r)
			}
			if got := r.Lost().String(); r.Role() == RoleLeader || got != tc.why {
				t.Fatalf("it is %v and says that it lost the lead for %s, want %s", r.Role(), got, tc.why)
			}
		}
	}
}

// TestRaft_ServiceHealth_HealthyLeaderHolds is the negative control: a leader
// that some client hears never cedes, even while a peer goes on saying that
// another one does not.
func TestRaft_ServiceHealth_HealthyLeaderHolds(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(3), serviceHealthOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	driveToLeader(t, r)
	et := r.opts.ElectionTicks
	termBefore := r.Term()

	for range 40 * et {
		r.NoteHeard()
		unheard(r)
		r.Tick()
		if r.Role() != RoleLeader || r.Term() != termBefore {
			t.Fatalf("healthy leader did not hold office: role=%v term=%d (was leader at %d)", r.Role(), r.Term(), termBefore)
		}
	}
}

// TestRaft_ServiceHealth_QuietPeersHoldLeader has peers that say nothing of the
// clients. The leader holds office for ever, so it leaves only on the word of
// one.
func TestRaft_ServiceHealth_QuietPeersHoldLeader(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(5), serviceHealthOptions())
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	driveToLeader(t, r)
	et := r.opts.ElectionTicks
	termBefore := r.Term()

	for range 40 * et {
		r.Step(Message{Kind: MsgAppResp, From: 2, To: r.id, Term: r.Term(), Granted: true, LastIndex: r.LastIndex()})
		r.Tick()
		if r.Role() != RoleLeader || r.Term() != termBefore {
			t.Fatalf("leader ceded with no word from its peers: role=%v", r.Role())
		}
	}
}

// TestRaft_ServiceHealth_RunOfAMuteLeader gives a leader a script, one letter
// for each tick: a u is a tick after a peer says that a client does not hear
// the leader, an h is one after a client says that it does, and a dot is one
// after nothing. It has to step down at the last tick of the script, or at none
// when it holds. A new leader, and one that a client hears, stay for fifty
// ticks. The run of a mute one takes twenty, two election timeouts, or as many
// of them as it is told. One that steps down is elected again, and the same has
// to come out.
func TestRaft_ServiceHealth_RunOfAMuteLeader(t *testing.T) {
	u := func(n int) string { return strings.Repeat("u", n) }
	quiet := func(n int) string { return strings.Repeat(".", n) }
	for _, tc := range []struct {
		name    string
		windows int
		script  string
		holds   bool
	}{
		{"a peer says it of a new leader", 0, u(50), false},
		{"a peer goes on for two timeouts", 0, quiet(50) + u(20), false},
		{"a peer goes on for one tick less", 0, quiet(50) + u(19) + quiet(60), true},
		{"a peer says it twice, just less than two timeouts apart", 0, quiet(50) + "u" + quiet(18) + "u", false},
		{"a peer says it twice, two timeouts apart", 0, quiet(50) + "u" + quiet(19) + "u" + quiet(60), true},
		{"a pause does not start the count again", 0, quiet(50) + u(5) + quiet(18) + "u", false},
		{"two timeouts without a word do", 0, quiet(50) + u(19) + quiet(20) + u(20), false},
		{"the last word has to be new", 0, quiet(50) + u(12) + quiet(12) + "u", false},
		{"a client hears it", 0, quiet(50) + u(19) + "h" + u(49), false},
		{"a client hears it, and says so every 49 ticks", 0, strings.Repeat("h"+u(48), 5) + "h" + quiet(60), true},
		{"with one timeout", 1, quiet(50) + u(10), false},
		{"with one timeout, one tick less", 1, quiet(50) + u(9) + quiet(60), true},
		{"with six timeouts", 6, quiet(50) + u(60), false},
	} {
		opts := serviceHealthOptions()
		opts.ServiceHealthWindows = tc.windows
		cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
		r, err := New(1, cfg, testRNG(7), opts)
		if err != nil {
			t.Fatalf("new: %v", err)
		}
		for range 2 {
			if r.Role() != RoleLeader {
				driveToLeader(t, r)
			}
			for i, what := range tc.script {
				switch what {
				case 'u':
					unheard(r)
				case 'h':
					r.NoteHeard()
				}
				r.Tick()
				if got, want := r.Role() == RoleLeader, tc.holds || i < len(tc.script)-1; got != want {
					t.Errorf("%s: after %d ticks of %d it leads: %t, want %t", tc.name, i+1, len(tc.script), got, want)
					break
				}
			}
		}
	}
}

// TestRaft_ServiceHealth_MuteLeaderLetsAPeerStandFirst has a leader that steps
// down because it is mute. Its election timer has to end after one of a peer
// that heard of it until then, whatever the two draw.
func TestRaft_ServiceHealth_MuteLeaderLetsAPeerStandFirst(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	for seed := uint64(1); seed <= 200; seed++ {
		r, err := New(1, cfg, testRNG(seed), serviceHealthOptions())
		if err != nil {
			t.Fatalf("new: %v", err)
		}
		driveToLeader(t, r)
		for range heardTimeouts * r.opts.ElectionTicks {
			unheard(r)
			r.Tick()
		}
		if r.Role() == RoleLeader {
			t.Fatalf("seed %d: it is mute, and does not step down", seed)
		}
		longest := 2*r.opts.ElectionTicks - 1 // of the timer of a peer, which began no later
		for range longest {
			if rd := r.Tick(); len(rd.Msgs) != 0 {
				t.Fatalf("seed %d: it stands for election before a peer had to", seed)
			}
		}
		for i := 0; i < 2*r.opts.ElectionTicks && r.prevotes == nil; i++ {
			r.Tick()
		}
		if r.prevotes == nil {
			t.Fatalf("seed %d: it never stands again", seed)
		}
	}
}

// TestRaft_ServiceHealth_HeardNodeStandsEarlier has followers whose leader
// falls silent. One that a client told that it does not hear the leader has to
// stand for election in the first half of the time in which the others do, and
// not always at the same tick.
func TestRaft_ServiceHealth_HeardNodeStandsEarlier(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	for _, tc := range []struct {
		told             bool
		earliest, latest int
	}{{true, 10, 15}, {false, 10, 19}} {
		at := map[int]int{} // how many stand at each tick
		for seed := uint64(1); seed <= 500; seed++ {
			r, err := New(1, cfg, testRNG(seed), serviceHealthOptions())
			if err != nil {
				t.Fatalf("new: %v", err)
			}
			r.Step(Message{Kind: MsgApp, From: 2, To: 1, Term: 1})
			if tc.told {
				r.NoteUnheard(2)
			}
			r.Step(Message{Kind: MsgApp, From: 2, To: 1, Term: 1})
			ticks := 0
			for ; r.prevotes == nil && ticks < 100; ticks++ {
				r.Tick()
			}
			at[ticks]++
		}
		if first, last := slices.Min(slices.Collect(maps.Keys(at))), slices.Max(slices.Collect(maps.Keys(at))); first != tc.earliest || last != tc.latest || len(at) != last-first+1 {
			t.Errorf("a client told it: %t; it stands at %v, want at every tick from %d to %d", tc.told, at, tc.earliest, tc.latest)
		}
	}
}

// TestRaft_ServiceHealth_FlagOffLeaderHolds confirms the option gates the
// behavior: with ServiceHealth off, the same mute pattern never cedes.
func TestRaft_ServiceHealth_FlagOffLeaderHolds(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, err := New(1, cfg, testRNG(9), DefaultOptions()) // ServiceHealth and CheckQuorum both off
	if err != nil {
		t.Fatalf("new: %v", err)
	}
	driveToLeader(t, r)
	et := r.opts.ElectionTicks
	termBefore := r.Term()

	for range 40 * et {
		unheard(r) // a no-op while the option is off
		r.Tick()
		if r.Role() != RoleLeader || r.Term() != termBefore {
			t.Fatalf("with the option off a mute leader must hold office, but it ceded to %v", r.Role())
		}
	}
}

// TestRaft_ServiceHealth_FollowerTellsItsLeader has a client tell a node that
// it does not hear another one. A follower says so on every MsgAppResp of one
// election timeout, when that one is its leader. It does not when it follows
// another node, when the client names none, or with the option off, and it does
// not go on with it under the next leader. A leader has nobody to say it to.
func TestRaft_ServiceHealth_FollowerTellsItsLeader(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	follow := func(opts Options, leader cluster.NodeID, term uint64) *Raft {
		r, err := New(1, cfg, testRNG(11), opts)
		if err != nil {
			t.Fatalf("new: %v", err)
		}
		r.Step(Message{Kind: MsgApp, From: leader, To: 1, Term: term})
		return r
	}
	tells := func(r *Raft, leader cluster.NodeID, term uint64) bool {
		rd := r.Step(Message{Kind: MsgApp, From: leader, To: 1, Term: term})
		if len(rd.Msgs) != 1 || rd.Msgs[0].Kind != MsgAppResp {
			t.Fatalf("follower did not answer a heartbeat with one MsgAppResp: %+v", rd.Msgs)
		}
		return rd.Msgs[0].Unheard
	}

	r := follow(serviceHealthOptions(), 2, 1)
	if tells(r, 2, 1) {
		t.Fatalf("it says it, and no client did")
	}
	for _, node := range []cluster.NodeID{cluster.None, 1, 3} {
		if r.NoteUnheard(node); tells(r, 2, 1) {
			t.Fatalf("its leader is node 2, and it says it of node %d", node)
		}
	}
	r.NoteUnheard(2)
	et := r.opts.ElectionTicks
	for i := 1; i <= 2*et; i++ {
		r.Tick()
		if got := tells(r, 2, 1); got != (i < et) {
			t.Fatalf("%d ticks after a client said so: %t", i, got)
		}
	}
	r.NoteUnheard(2)
	if tells(r, 3, 2) {
		t.Fatalf("it says of the next leader what a client said of the one before")
	}

	lead := follow(serviceHealthOptions(), 2, 1)
	driveToLeader(t, lead)
	lead.NoteUnheard(1)
	if tells(lead, 2, lead.Term()+1) {
		t.Fatalf("a node that led says of the next leader what a client said of it")
	}

	off := follow(DefaultOptions(), 2, 1)
	if off.NoteUnheard(2); tells(off, 2, 1) {
		t.Fatalf("the option is off, and it says it")
	}
}
