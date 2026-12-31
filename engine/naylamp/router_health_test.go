package naylamp

import (
	"fmt"
	"slices"
	"strings"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/vector"
)

// line is one line of a script: what happens at a tick, and what a router does
// then. At a tick without a line it does nothing.
//
// What happens is nothing but the tick, or an operation that begins, "write" of
// vector 1, "write 2" of another one, or "search", or an answer of a node to
// the last request that it got: "2 serves", "2 is not ready", or a NotLeader
// that names node 1, "2 sends to 1", or none, "2 sends to 0". "2 serves 1" is
// about the first request that it got, and not the last. The answer to who
// leads is "2 names 1", and "2 names 1 37" is one to the question of tick 37,
// and not to the last one.
//
// What the router does is to send "1 write", "1 search", or "1?", which asks
// node 1 who leads, with "not 3" when the router does not hear the node 3 that
// node 1 named. An "h" at the end tells node 1 that the router hears it. "by 1"
// is an operation that ends because node 1 served it, and "given up" is one
// that ends with no attempts left.
type line struct {
	at   cluster.Tick
	does string
	out  string
}

// rounds is a line for each round of questions between two ticks, all the same.
func rounds(from, to cluster.Tick, out string) []line {
	var ls []line
	for at := from; at <= to; at += defaultProbeTicks {
		ls = append(ls, line{at, "", out})
	}
	return ls
}

// script is a router over some groups, and what it has sent.
type script struct {
	t      *testing.T
	name   string
	router *Router
	now    cluster.Tick
	sent   map[cluster.NodeID][]uint64 // the ids of the requests that each node got
	asked  cluster.Tick                // when the last question went out
	writes map[uint64]bool             // whether each request is a write
	ops    []uint64                    // the operations that have not ended
}

func newScript(t *testing.T, name string, groups []cluster.Config, opts RouterOptions) *script {
	t.Helper()
	router, err := NewRouterWithOptions(routerID, cluster.ShardMap{Groups: groups}, opts)
	if err != nil {
		t.Fatalf("%s: new router: %v", name, err)
	}
	return &script{t: t, name: name, router: router, sent: map[cluster.NodeID][]uint64{}, writes: map[uint64]bool{}}
}

// play runs the lines, and every tick up to each of them.
func (s *script) play(lines ...line) {
	s.t.Helper()
	for i, l := range lines {
		want := func(out, want string) {
			if out != want {
				s.t.Fatalf("%s, line %d, tick %d, %q: it does %q, want %q", s.name, i+1, s.now, l.does, out, want)
			}
		}
		if s.now >= l.at && l.does == "" {
			s.t.Fatalf("%s, line %d: tick %d has passed", s.name, i+1, l.at)
		}
		for s.now < l.at {
			s.now++
			out := s.does(s.router.Tick(s.now))
			if s.now == l.at && l.does == "" {
				want(out, l.out)
			} else {
				want(out, "")
			}
		}
		if l.does != "" {
			want(s.happens(l.does), l.out)
		}
	}
}

// does says what some frames are, and how the operations that have a result
// ended.
func (s *script) does(frames [][]byte, err error) string {
	s.t.Helper()
	if err != nil {
		s.t.Fatalf("%s, tick %d: %v", s.name, s.now, err)
	}
	var said []string
	for _, frame := range frames {
		env, _ := cluster.DecodeMessage(frame)
		req, derr := DecodeClientRequest(env)
		if derr != nil {
			s.t.Fatalf("%s, tick %d: %v", s.name, s.now, derr)
		}
		what := fmt.Sprintf("%d %s", env.To, map[ClientOp]string{ReqUpsert: "write", ReqSearch: "search"}[req.Op])
		if req.Op == ReqLeader {
			what, s.asked = fmt.Sprintf("%d?", env.To), s.now
			if req.ID != 0 {
				what += fmt.Sprintf(" not %d", req.ID)
			}
		} else {
			s.sent[env.To], s.writes[req.ReqID] = append(s.sent[env.To], req.ReqID), req.Op == ReqUpsert
		}
		if req.Heard {
			what += " h"
		}
		said = append(said, what)
	}
	s.ops = slices.DeleteFunc(s.ops, func(op uint64) bool {
		res, ended := s.router.Result(op)
		switch {
		case !ended:
			return false
		case res.Exhausted:
			said = append(said, "given up")
		case res.Index > 0:
			said = append(said, fmt.Sprintf("by %d", res.Index))
		default:
			said = append(said, fmt.Sprintf("by %d", res.Neighbors[0].ID))
		}
		return true
	})
	return strings.Join(said, ", ")
}

// happens has something happen, and says what the router does.
func (s *script) happens(what string) string {
	s.t.Helper()
	var op uint64
	var frames [][]byte
	var err error
	switch what {
	case "write":
		op, frames, err = s.router.Upsert(1, []float32{1, 0, 0})
	case "write 2":
		op, frames, err = s.router.Upsert(2, []float32{1, 0, 0})
	case "search":
		op, frames, err = s.router.Search([]float32{1, 0, 0}, 1)
	default:
		return s.does(s.router.HandleMessage(s.answer(what)))
	}
	s.ops = append(s.ops, op)
	return s.does(frames, err)
}

// answer is the frame of an answer.
func (s *script) answer(what string) []byte {
	s.t.Helper()
	words := strings.Fields(what)
	number := func(i int) (n uint64) {
		if i < len(words) {
			if _, err := fmt.Sscan(words[i], &n); err != nil {
				s.t.Fatalf("%s, tick %d, %q: %v", s.name, s.now, what, err)
			}
		}
		return n
	}
	from := cluster.NodeID(number(0))
	request := func(nth uint64) uint64 {
		got := s.sent[from]
		if nth == 0 {
			nth = uint64(len(got))
		}
		return got[nth-1]
	}
	var resp ClientResponse
	switch words[1] {
	case "serves": // the index of the write, or the id of the neighbor, is the one of the node
		resp = ClientResponse{ReqID: request(number(2)), Status: StatusOK}
		if s.writes[resp.ReqID] {
			resp.Index = uint64(from)
		} else {
			resp.Neighbors = []vector.Neighbor{{ID: uint64(from)}}
		}
	case "sends":
		resp = ClientResponse{ReqID: request(0), Status: StatusNotLeader, Leader: cluster.NodeID(number(3))}
	case "is":
		resp = ClientResponse{ReqID: request(0), Status: StatusNotReady}
	case "names":
		resp = ClientResponse{ReqID: uint64(s.asked), Status: StatusLeader, Leader: cluster.NodeID(number(2))}
		if len(words) > 3 {
			resp.ReqID = number(3)
		}
	default:
		s.t.Fatalf("%s, tick %d: %q is not in the language of the scripts", s.name, s.now, what)
	}
	return mustEncodeRespFrom(s.t, from, resp)
}

// groupsOf is one group for each argument, of the nodes that it has.
func groupsOf(groups ...[]cluster.NodeID) []cluster.Config {
	cfgs := make([]cluster.Config, len(groups))
	for i, ids := range groups {
		for _, id := range ids {
			cfgs[i].Nodes = append(cfgs[i].Nodes, cluster.NodeAddr{ID: id})
		}
	}
	return cfgs
}

// TestRouter_AsksWhoLeads reads what a client with the signal on says to the
// three nodes of a group when its leader does not answer. Node 1 leads, and has
// served it until then.
func TestRouter_AsksWhoLeads(t *testing.T) {
	served := []line{{1, "write", "1 write"}, {1, "1 serves", "by 1"}, {2, "write", "1 write h"}}
	for _, tc := range []struct {
		name  string
		lines []line
	}{
		{"it is there, and its disk is slow", []line{
			{27, "", "1? h, 2?, 3?"}, {27, "1 names 1", ""},
			{52, "", "1? h, 2?, 3?"}, {52, "2 names 1", ""}, {52, "1 names 1", ""}, {53, "3 names 1", ""},
			{60, "search", "1 search h"}, {60, "1 serves", "by 1"},
			{77, "", "1? h, 2? h, 3? h"}, {77, "1 names 1", ""},
			{102, "", "1 write h, 1? h, 2?, 3?"}, {102, "1 names 1", ""}, {110, "1 serves", "by 1"},
		}},
		{"another one leads", []line{
			{10, "write", "1 write h"}, {20, "search", "1 search h"},
			{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}, {27, "3 names 0", ""},
			{37, "", "1?, 2? h, 3? h"}, {37, "2 names 3", ""}, {38, "3 names 3", "3 write h, 3 write h, 3 search h"},
			{39, "1 names 1", ""}, {39, "1 serves 2", ""},
			{39, "3 serves 1", "by 3"}, {40, "3 serves 2", "by 3"}, {40, "3 serves 3", "by 3"},
			{50, "write", "3 write h"}, {50, "3 serves", "by 3"},
		}},
		{"another one leads, and falls silent too", []line{
			{27, "", "1? h, 2?, 3?"}, {27, "3 names 0", ""}, {37, "", "1?, 2?, 3? h"}, {37, "3 names 0", ""},
			{47, "", "1?, 2?, 3? h"}, {47, "3 names 0", ""}, {52, "", "1 write"}, {57, "", "1?, 2?, 3? h"},
			{57, "3 names 3", "3 write h"},
			{82, "", "1?, 2?, 3? h"}, {82, "2 names 3", ""}, {92, "", "1?, 2? h, 3?"}, {92, "2 names 1", ""},
			{102, "", "1?, 2? h, 3?"}, {102, "2 names 3", ""}, {107, "", "3 write"}, {112, "", "1?, 2? not 3 h, 3?"},
			{112, "1 names 1", "1 write h"}, {112, "1 serves", "by 1"},
		}},
		{"the others name it", []line{
			{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}, {27, "3 names 1", ""},
			{37, "", "1?, 2? h, 3? h"}, {37, "2 names 1", ""}, {37, "3 names 1", ""},
			{47, "", "1?, 2? h, 3? h"}, {47, "2 names 1", ""}, {47, "3 names 1", ""},
			{52, "", "1 write"},
			{57, "", "1?, 2? not 1 h, 3? not 1 h"}, {57, "2 names 1", ""}, {57, "3 names 0", ""},
			{67, "", "1?, 2? not 1 h, 3? h"}, {67, "2 names 0", ""}, {67, "3 names 0", ""},
			{77, "", "1?, 2? h, 3? h"}, {77, "2 names 2", "2 write h"},
			{77, "2 is not ready", ""}, {78, "", "2 write h"}, {78, "2 serves", "by 2"},
		}},
		{"it answers now and then", []line{
			{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}, {37, "", "1?, 2? h, 3?"}, {37, "2 names 1", ""},
			{47, "", "1?, 2? h, 3?"}, {47, "2 names 1", ""}, {48, "1 names 1 37", "1 write h"},
			{73, "", "1? h, 2? h, 3?"}, {73, "2 names 1", ""}, {83, "", "1?, 2? h, 3?"}, {83, "2 names 1", ""},
			{93, "", "1?, 2? h, 3?"}, {93, "2 names 1", ""}, {98, "", "1 write"}, {103, "", "1?, 2? not 1 h, 3?"},
			{104, "1 serves", "by 1"},
		}},
		{"it answers the second question", []line{
			{27, "", "1? h, 2?, 3?"}, {30, "write", "1 write"}, {37, "", "1?, 2?, 3?"}, {38, "write", "1 write"},
			{39, "1 names 1", "1 write h, 1 write h"}, {40, "1 serves 2", ""}, {40, "1 serves 3", ""},
			{40, "1 serves 4", "by 1"}, {40, "1 serves 5", "by 1"}, {40, "1 serves 6", "by 1"},
		}},
		{"it sends to another one, which leads soon after", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 sends to 3", "3 write"}, {28, "3 names 0", ""},
			{37, "", "1? h, 2?, 3? h"}, {37, "3 names 3", ""}, {38, "3 serves", "by 3"},
		}},
		{"it answers once, and names nobody", []line{
			{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}, {37, "", "1?, 2? h, 3?"}, {37, "2 names 1", ""},
			{47, "", "1?, 2? h, 3?"}, {47, "2 names 1", ""}, {47, "1 names 0", ""}, {52, "", ""},
			{57, "", "1? h, 2? h, 3?"}, {57, "2 names 1", ""}, {67, "", "1?, 2? h, 3?"}, {67, "2 names 1", ""},
			{77, "", "1?, 2? h, 3?"}, {77, "2 names 1", ""}, {87, "", "1?, 2? not 1 h, 3?"}, {88, "1 serves", "by 1"},
		}},
		{"the client hears nobody for a while", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}}, rounds(37, 47, "1?, 2?, 3?"), []line{{52, "", "1 write"}}, rounds(57, 97, "1?, 2?, 3?"),
			[]line{{98, "2 names 1", ""}, {98, "1 names 1", "1 write h"}, {99, "1 serves", "by 1"}},
			// and after that it does not hear the leader
			[]line{{100, "write", "1 write h"}, {125, "", "1? h, 2? h, 3?"}, {125, "2 names 1", ""},
				{135, "", "1?, 2? h, 3?"}, {135, "2 names 1", ""}, {145, "", "1?, 2? h, 3?"}, {145, "2 names 1", ""},
				{150, "", "1 write"}, {155, "", "1?, 2? not 1 h, 3?"}, {156, "1 serves", "by 1"}},
		)},
		{"an answer takes long to arrive", []line{
			{27, "", "1? h, 2?, 3?"}, {37, "", "1?, 2?, 3?"}, {47, "", "1?, 2?, 3?"}, {50, "1 names 1 27", ""}, {52, "1 serves", "by 1"},
		}},
		{"its answers arrive in another order", []line{
			{27, "", "1? h, 2?, 3?"}, {37, "", "1?, 2?, 3?"}, {47, "", "1?, 2?, 3?"},
			{48, "1 names 0 37", ""}, {48, "1 names 0 27", ""}, {48, "1 names 1 47", ""}, {49, "1 serves", "by 1"},
		}},
		{"it serves, and what it says to the question is lost", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 serves", "by 1"}, {30, "write", "1 write h"}, {30, "1 serves", "by 1"},
			{40, "write", "1 write h"}, {41, "", "1? h, 2?, 3?"}, {41, "1 names 1", ""}, {42, "1 serves", "by 1"},
		}},
		{"it serves, and then another one leads", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 serves", "by 1"}, {29, "2 names 2", ""}, {30, "write", "2 write h"}, {30, "2 serves", "by 2"},
		}},
		{"the answer to a question of before arrives when another one leads", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "3 names 3", "3 write h"}, {29, "3 serves", "by 3"}, {100, "write", "3 write"},
			{125, "", "1?, 2?, 3?"}, {125, "1 names 1 27", ""}, {125, "3 names 3", ""}, {126, "3 serves", "by 3"},
		}},
		{"the answer to a question of before arrives when nobody waits", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 serves", "by 1"}, {60, "2 names 2 27", ""}, {61, "write", "1 write h"}, {61, "1 serves", "by 1"},
		}},
		{"an answer is to a client that had its id before", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "2 names 2 5000", ""}, {28, "1 names 0 5000", ""},
			{37, "", "1? h, 2? h, 3?"}, {37, "1 names 1", "1 write h"}, {38, "1 serves", "by 1"},
		}},
		{"it says that it does not lead", []line{
			{26, "1 sends to 3", "3 write"}, {51, "", "1? h, 2?, 3?"}, {51, "3 sends to 0", ""},
			{51, "3 names 0", ""}, {51, "1 names 2", ""}, {51, "2 names 2", "2 write h"}, {51, "2 serves", "by 2"},
		}},
		{"each one sends to the next, and another one leads", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 sends to 2", "2 write"}, {28, "2 sends to 3", "3 write"}, {28, "3 sends to 1", ""},
			{28, "2 names 2", "2 write h"}, {30, "2 serves", "by 2"},
		}},
		{"each one sends to the next, and it leads", []line{
			{27, "", "1? h, 2?, 3?"}, {28, "1 sends to 2", "2 write"}, {28, "2 sends to 3", "3 write"}, {28, "3 sends to 1", ""},
			{28, "1 names 1", "1 write h"}, {30, "1 serves", "by 1"},
		}},
	} {
		s := newScript(t, tc.name, groupsOf([]cluster.NodeID{1, 2, 3}), RouterOptions{ServiceHealth: true})
		s.play(served...)
		s.play(tc.lines...)
		s.play(line{at: 1000})
	}
}

// TestRouter_AsksWhoLeadsInAGroup has two groups, and then a group of one node
// with times of its own. Only the nodes of a group for which an operation waits
// are asked.
func TestRouter_AsksWhoLeadsInAGroup(t *testing.T) {
	on := RouterOptions{ServiceHealth: true}
	two := groupsOf([]cluster.NodeID{1, 2}, []cluster.NodeID{4, 5})
	for _, tc := range []struct {
		name   string
		groups []cluster.Config
		opts   RouterOptions
		lines  []line
	}{
		{"the leader of the second one is silent", two, on, []line{
			{1, "search", "1 search, 4 search"}, {1, "1 serves", ""},
			{26, "", "4?, 5?"}, {26, "1 names 1", ""}, {26, "99 names 99", ""}, {36, "", "4?, 5?"},
			{36, "5 names 5", "5 search h"}, {36, "5 serves", "by 1"}, {37, "search", "1 search h, 5 search h"},
			{38, "5 serves", ""}, {62, "", "1? h, 2?"}, {62, "1 names 1", ""}, {63, "1 serves", "by 1"},
		}},
		{"both are", two, on, []line{
			{1, "search", "1 search, 4 search"}, {26, "", "1?, 2?, 4?, 5?"}, {26, "2 names 2", "2 search h"},
			{26, "2 serves", ""}, {36, "", "4?, 5?"}, {36, "4 serves", "by 2"},
		}},
		{"one of them was only slow", two, on, []line{
			{1, "search", "1 search, 4 search"}, {26, "", "1?, 2?, 4?, 5?"}, {27, "1 serves", ""},
			{36, "", "4?, 5?"}, {36, "4 serves", "by 1"},
		}},
		{"a write waits for each, and a search for the second one", two, on, []line{
			{1, "write 2", "1 write"}, {1, "write", "4 write"}, {2, "search", "1 search, 4 search"},
			{26, "", "1?, 2?, 4?, 5?"}, {27, "1 serves 2", ""}, {36, "", "1? h, 2?, 4?, 5?"}, {36, "1 names 1", "1 write h"},
			{36, "1 serves", "by 1"}, {37, "4 serves 1", "by 4"}, {37, "4 serves 2", "by 1"},
		}},
		{"nobody waits any more", groupsOf([]cluster.NodeID{1}), RouterOptions{ServiceHealth: true, RetransmitTicks: 10, ProbeTicks: 4}, []line{
			{1, "write", "1 write"}, {6, "", "1?"}, {10, "", "1?"}, {11, "", "1 write"}, {14, "", "1?"}, {18, "", "1?"},
			{21, "", "1 write"}, {22, "", "1?"}, {26, "", "1?"}, {30, "", "1?"}, {31, "", "given up"},
			{40, "write", "1 write"}, {41, "", "1?"}, {41, "1 names 1", ""}, {42, "1 serves", "by 1"},
			{43, "write", "1 write h"}, {43, "1 serves", "by 1"}, {53, "write", "1 write"}, {53, "1 serves", "by 1"},
		}},
		{"it asks seldom", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true, RetransmitTicks: 10, ProbeTicks: 8}, []line{
			{1, "write", "1 write"}, {6, "", "1?, 2?"}, {6, "2 names 1", ""}, {11, "", "1 write"}, {14, "", "1?, 2? h"}, {14, "2 names 1", ""},
			{21, "", "1 write"}, {22, "", "1?, 2? h"}, {22, "2 names 1", ""}, {30, "", "1?, 2? not 1 h"},
			{31, "", "1 write"}, {31, "1 serves", "by 1"},
		}},
		{"what was lost was the last attempt", groupsOf([]cluster.NodeID{1}), on, slices.Concat(
			[]line{{1, "write", "1 write"}}, rounds(26, 46, "1?"), []line{{51, "", "1 write"}}, rounds(56, 96, "1?"),
			[]line{{101, "", "1 write"}, {106, "", "1?"}, {107, "1 names 1", "given up"}, {107, "write", "1 write h"}, {108, "1 serves", "by 1"}},
		)},
	} {
		s := newScript(t, tc.name, tc.groups, tc.opts)
		s.play(tc.lines...)
		s.play(line{at: 1000})
	}
}

// TestRouter_WaitsForASlowLeader has a node that leads and serves nothing, and
// reads the ticks at which a write goes to it, and the one at which the client
// gives it up. The write waits longer only while the client hears that the node
// is there.
func TestRouter_WaitsForASlowLeader(t *testing.T) {
	for _, tc := range []struct {
		name    string
		on      bool // whether the client has the signal on
		answers bool // whether the node says that it leads
		want    []cluster.Tick
	}{
		{"it says that it leads", true, true, []cluster.Tick{1, 101, 301, 501}},
		{"it says nothing", true, false, []cluster.Tick{1, 51, 101, 151}},
		{"nobody asks it", false, true, []cluster.Tick{1, 51, 101, 151}},
	} {
		s := newScript(t, tc.name, groupsOf([]cluster.NodeID{1}), RouterOptions{ServiceHealth: tc.on})
		s.play(line{1, "write", "1 write"})
		went := []cluster.Tick{1}
		for len(s.ops) > 0 && s.now < 1000 {
			s.now++
			did := s.does(s.router.Tick(s.now))
			if strings.Contains(did, "write") || strings.Contains(did, "given up") {
				went = append(went, s.now)
			}
			if strings.Contains(did, "?") && tc.answers {
				if did := s.happens("1 names 1"); did != "" {
					t.Fatalf("%s, tick %d: after its answer the router does %q", tc.name, s.now, did)
				}
			}
		}
		if !slices.Equal(went, tc.want) {
			t.Errorf("%s: the write goes out, and is given up, at %v, want %v", tc.name, went, tc.want)
		}
	}
}

// TestRouter_ForgetsWhatItHeard numbers the requests of a router anew. What it
// has heard was about the numbers before, so the next attempt does not say that
// the node is heard, and it does not wait longer for it.
func TestRouter_ForgetsWhatItHeard(t *testing.T) {
	s := newScript(t, "numbered anew", groupsOf([]cluster.NodeID{1}), RouterOptions{ServiceHealth: true, FirstRequest: 5000})
	s.play(line{1, "write", "1 write"}, line{1, "1 serves", "by 1"}, line{2, "write", "1 write h"}, line{2, "1 serves", "by 1"})
	s.router.NumberFrom(10)
	s.play(line{3, "write", "1 write"}, line{28, "", "1?"}, line{38, "", "1?"}, line{48, "", "1?"}, line{53, "", "1 write"})
}

// TestRouter_WaitsAsLongAsTheSilence reads in which round of questions a client
// says first that it does not hear node 1. Each letter is a round: in an a node
// 2 answers and names node 1, and in a dot nobody answers.
func TestRouter_WaitsAsLongAsTheSilence(t *testing.T) {
	a, silent := func(n int) string { return strings.Repeat("a", n) }, func(n int) string { return strings.Repeat(".", n) }
	for _, rounds := range []string{
		a(3),
		silent(1) + a(4),
		silent(10) + a(13),
		a(2) + silent(10) + a(11),
		silent(10) + a(1) + silent(2) + a(12),
		"a.a.a.a",
		silent(50) + a(53),
		silent(60) + a(53),
	} {
		s := newScript(t, rounds, groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(line{1, "write", "1 write"})
		round, first := 0, 0
		for first == 0 && s.now < 2000 {
			s.now++
			did := s.does(s.router.Tick(s.now))
			if strings.Contains(did, "given up") {
				s.happens("write")
			}
			if !strings.Contains(did, "?") {
				continue
			}
			round++
			if strings.Contains(did, "2? not 1") {
				first = round
			}
			if round > len(rounds) || rounds[round-1] == 'a' {
				s.happens("2 names 1")
			}
		}
		if first != len(rounds)+1 {
			t.Errorf("%s: the client says it in round %d, want %d", rounds, first, len(rounds)+1)
		}
	}
}

// TestRouter_TheSilenceOfAnIdleClient has the link of a client go down when the
// answer to its write is on its way. The client is idle then for two hundred
// ticks, and writes again. When nobody has answered its last question by then,
// its link can have been down for all that time, and it waits as long for node
// 1, whether node 2 answers the first question after that or the second one. An
// answer to an earlier client says nothing. When node 2 did answer that
// question, and its answer took long, three rounds are enough.
func TestRouter_TheSilenceOfAnIdleClient(t *testing.T) {
	for _, tc := range []struct {
		idle    string       // what comes while the client is idle
		answers cluster.Tick // the first question after that which node 2 answers
		want    cluster.Tick // and when it is told that the client does not hear node 1
	}{
		{"2 names 1 5000", 228, 228 + 10*(3+(228-26)/10)},
		{"2 names 1 5000", 238, 238 + 10*(3+(238-26)/10)},
		{"2 names 1 26", 228, 228 + 10*3},
	} {
		s := newScript(t, tc.idle, groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(line{1, "write", "1 write"}, line{26, "", "1?, 2?"}, line{27, "1 serves", "by 1"}, line{100, tc.idle, ""}, line{227, "write", "1 write"})
		told := false
		for !told && s.now < 1000 {
			s.now++
			did := s.does(s.router.Tick(s.now))
			told = strings.Contains(did, "2? not 1")
			if strings.Contains(did, "given up") {
				s.happens("write")
			}
			if strings.Contains(did, "2?") && s.now >= tc.answers {
				s.happens("2 names 1")
			}
		}
		if s.now != tc.want {
			t.Errorf("%s, and node 2 answers from tick %d on: it is told at %d, want %d", tc.idle, tc.answers, s.now, tc.want)
		}
	}
}

// TestRouter_FollowsInOrder has fifty writes and fifty searches wait for node 1
// when node 2 says that it leads. All of them go to it, first the writes and
// then the searches, in the order in which they began.
func TestRouter_FollowsInOrder(t *testing.T) {
	const each = 50
	s := newScript(t, "in order", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
	s.play(line{1, "", ""})
	var want, went []string
	for n := 1; n <= each; n++ {
		if _, _, err := s.router.Search([]float32{1, 0, 0}, n); err != nil {
			t.Fatalf("search: %v", err)
		}
		if _, _, err := s.router.Upsert(uint64(n), []float32{1, 0, 0}); err != nil {
			t.Fatalf("upsert: %v", err)
		}
		want = append(want, fmt.Sprintf("write %d", n))
	}
	for n := 1; n <= each; n++ {
		want = append(want, fmt.Sprintf("search for %d", n))
	}
	s.play(line{26, "", "1?, 2?"})
	frames, err := s.router.HandleMessage(s.answer("2 names 2"))
	if err != nil {
		t.Fatalf("the answer: %v", err)
	}
	for _, frame := range frames {
		env, _ := cluster.DecodeMessage(frame)
		req, derr := DecodeClientRequest(env)
		if derr != nil || env.To != 2 {
			t.Fatalf("a request for node %d: %v", env.To, derr)
		}
		if req.Op == ReqUpsert {
			went = append(went, fmt.Sprintf("write %d", req.ID))
		} else {
			went = append(went, fmt.Sprintf("search for %d", req.K))
		}
	}
	if !slices.Equal(went, want) {
		t.Errorf("what follows is %v, want %v", went, want)
	}
}
