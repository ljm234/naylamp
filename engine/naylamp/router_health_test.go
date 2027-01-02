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
// about the first request that it got, and not the last, and so is
// "2 sends 1 to 3". The answer to who leads is "2 names 1", and "2 names 1 37"
// is one to the question of tick 37, and not to the last one.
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

// rounds is a line for each round of questions between two ticks, all the same,
// and for each answer to it, after which the router does nothing.
func rounds(from, to cluster.Tick, out string, answers ...string) []line {
	var ls []line
	for at := from; at <= to; at += defaultProbeTicks {
		ls = append(ls, line{at, "", out})
		for _, answer := range answers {
			ls = append(ls, line{at, answer, ""})
		}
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
		nth := uint64(0)
		if words[2] != "to" {
			nth = number(2)
		}
		resp = ClientResponse{ReqID: request(nth), Status: StatusNotLeader, Leader: cluster.NodeID(number(len(words) - 1))}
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
		{"another one leads, and falls silent too", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "3 names 0", ""}}, rounds(37, 47, "1?, 2?, 3? h", "3 names 0"),
			[]line{{52, "", "1 write"}, {57, "", "1?, 2?, 3? h"}, {57, "3 names 3", "3 write h"}},
			[]line{{82, "", "1?, 2?, 3? h"}, {82, "2 names 3", ""}}, rounds(92, 102, "1?, 2? h, 3?", "2 names 1"),
			rounds(112, 132, "1?, 2? h, 3?", "2 names 3"),
			[]line{{142, "", "1?, 2? not 3 h, 3?"}, {142, "1 names 1", "1 write h"}, {142, "1 serves", "by 1"}},
		)},
		{"it is another one that falls silent, after the first answer", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "3 names 0", ""}, {27, "2 names 3", ""}, {37, "", "1?, 2? h, 3? h"}, {37, "2 names 3", ""}},
			rounds(47, 47, "1?, 2? h, 3?", "2 names 3"), []line{{52, "", "1 write"}}, rounds(57, 67, "1?, 2? h, 3?", "2 names 3"),
			[]line{{77, "", "1?, 2? not 3 h, 3?"}, {77, "1 serves", "by 1"}},
		)},
		{"it answers once after a long time, and falls silent", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "1 names 0", ""}, {37, "", "1? h, 2?, 3?"}, {37, "2 names 1", ""}},
			rounds(47, 47, "1?, 2? h, 3?", "2 names 1"), []line{{52, "", ""}}, rounds(57, 67, "1?, 2? h, 3?", "2 names 1"),
			rounds(77, 97, "1?, 2? not 1 h, 3?", "2 names 1"),
			[]line{{102, "", "1 write"}, {107, "", "1?, 2? not 1 h, 3?"}, {107, "2 names 1", ""}, {108, "1 names 0 37", ""}},
			// what went out after that question may not have got there, so it has as
			// long again, and twice as long as that answer took
			[]line{{117, "", "1? h, 2? h, 3?"}, {117, "2 names 1", ""}}, rounds(127, 297, "1?, 2? h, 3?", "2 names 1"),
			[]line{{302, "", "1 write"}}, rounds(307, 367, "1?, 2? h, 3?", "2 names 1"),
			[]line{{377, "", "1?, 2? not 1 h, 3?"}, {378, "1 serves", "by 1"}},
		)},
		{"another one serves, and falls silent at the next operation", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}}, rounds(37, 47, "1?, 2? h, 3?", "2 names 1"), []line{{52, "", "1 write"}},
			rounds(57, 77, "1?, 2? h, 3?", "2 names 1"),
			[]line{{87, "", "1?, 2? not 1 h, 3?"}, {87, "3 names 3", "3 write h"}, {88, "3 serves", "by 3"}},
			// that node 2 named node 1 is old news now
			[]line{{89, "write", "3 write h"}, {114, "", "1?, 2?, 3? h"}, {115, "3 serves", "by 3"}},
		)},
		{"the others name it", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}, {27, "3 names 1", ""}},
			rounds(37, 47, "1?, 2? h, 3? h", "2 names 1", "3 names 1"), []line{{52, "", "1 write"}},
			rounds(57, 77, "1?, 2? h, 3? h", "2 names 1", "3 names 1"),
			[]line{{87, "", "1?, 2? not 1 h, 3? not 1 h"}, {87, "2 names 1", ""}, {87, "3 names 0", ""},
				{97, "", "1?, 2? not 1 h, 3? h"}, {97, "2 names 0", ""}, {97, "3 names 0", ""},
				{107, "", "1?, 2? h, 3? h"}, {107, "2 names 2", "2 write h"},
				{107, "2 is not ready", ""}, {108, "", "2 write h"}, {108, "2 serves", "by 2"}},
		)},
		{"it answers now and then", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "2 names 1", ""}}, rounds(37, 47, "1?, 2? h, 3?", "2 names 1"),
			[]line{{48, "1 names 1 37", "1 write h"}, {73, "", "1? h, 2? h, 3?"}, {73, "2 names 1", ""}},
			// at 73 it had owed an answer since 37, which is four rounds to come back,
			// and two more because its last one took 11 ticks
			rounds(83, 93, "1?, 2? h, 3?", "2 names 1"), []line{{98, "", "1 write"}}, rounds(103, 153, "1?, 2? h, 3?", "2 names 1"),
			[]line{{163, "", "1?, 2? not 1 h, 3?"}, {164, "1 serves", "by 1"}},
		)},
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
			{77, "", "1?, 2? h, 3?"}, {77, "2 names 1", ""}, {87, "", "1?, 2? h, 3?"}, {87, "2 names 1", ""},
			{97, "", "1?, 2? not 1 h, 3?"}, {98, "1 serves", "by 1"},
		}},
		{"the client hears nobody for a while", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}}, rounds(37, 47, "1?, 2?, 3?"), []line{{52, "", "1 write"}}, rounds(57, 97, "1?, 2?, 3?"),
			[]line{{98, "2 names 1", ""}, {98, "1 names 1", "1 write h"}, {99, "1 serves", "by 1"}},
			// and after that it does not hear the leader
			[]line{{100, "write", "1 write h"}, {125, "", "1? h, 2? h, 3?"}, {125, "2 names 1", ""}},
			rounds(135, 145, "1?, 2? h, 3?", "2 names 1"), []line{{150, "", "1 write"}},
			rounds(155, 175, "1?, 2? h, 3?", "2 names 1"),
			[]line{{185, "", "1?, 2? not 1 h, 3?"}, {186, "1 serves", "by 1"}},
		)},
		{"another one leads, which was not heard a long time ago", slices.Concat(
			[]line{{27, "", "1? h, 2?, 3?"}, {27, "3 names 1", ""}}, rounds(37, 47, "1?, 2?, 3? h", "3 names 1"),
			[]line{{52, "", "1 write"}}, rounds(57, 67, "1?, 2?, 3? h", "3 names 1"), []line{{68, "1 serves", "by 1"}},
			// and when it leads, nobody answers for a while
			[]line{{600, "write", "1 write"}, {600, "1 sends to 2", "2 write"}, {601, "", "1? h, 2?, 3?"}},
			rounds(611, 641, "1?, 2?, 3?"), []line{{641, "3 names 2", ""}, {650, "", "2 write"}, {651, "", "1?, 2?, 3? h"}, {652, "2 serves", "by 2"}},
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
			{22, "", "1?"}, {26, "", "1?"}, {30, "", "1?"}, {31, "", "1 write"}, {34, "", "1?"}, {38, "", "1?"}, {42, "", "1?"},
			{46, "", "1?"}, {50, "", "1?"}, {54, "", "1?"}, {58, "", "1?"}, {62, "", "1?"}, {66, "", "1?"}, {70, "", "1?"}, {71, "", "given up"},
			{80, "write", "1 write"}, {81, "", "1?"}, {81, "1 names 1", ""}, {82, "1 serves", "by 1"},
			{83, "write", "1 write h"}, {83, "1 serves", "by 1"}, {93, "write", "1 write"}, {93, "1 serves", "by 1"},
		}},
		{"it asks seldom", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true, RetransmitTicks: 10, ProbeTicks: 8}, []line{
			{1, "write", "1 write"}, {1, "1 serves", "by 1"}, {2, "write", "1 write h"}, {7, "", "1? h, 2?"}, {7, "2 names 1", ""},
			{12, "", "1 write"}, {15, "", "1?, 2? h"}, {15, "2 names 1", ""}, {23, "", "1?, 2? h"}, {23, "2 names 1", ""},
			{31, "", "1?, 2? h"}, {31, "2 names 1", ""}, {32, "", "1 write"}, {39, "", "1?, 2? not 1 h"}, {40, "1 serves", "by 1"},
		}},
		{"what was lost was the last attempt", groupsOf([]cluster.NodeID{1}), on, slices.Concat(
			[]line{{1, "write", "1 write"}}, rounds(26, 46, "1?"), []line{{51, "", "1 write"}}, rounds(56, 146, "1?"),
			[]line{{151, "", "1 write"}, {156, "", "1?"}, {157, "1 names 1", "given up"}, {157, "write", "1 write h"}, {158, "1 serves", "by 1"}},
		)},
	} {
		s := newScript(t, tc.name, tc.groups, tc.opts)
		s.play(tc.lines...)
		s.play(line{at: 1000})
	}
}

// TestRouter_WaitsForASlowLeader has a node that leads and serves nothing, and
// reads the ticks at which a write goes to it, and the one at which the client
// gives it up. With the signal each attempt waits for twice as long as the one
// before, up to sixteen times as long as the first one, and for twice as long
// again while the client hears that the node is there.
func TestRouter_WaitsForASlowLeader(t *testing.T) {
	for _, tc := range []struct {
		name    string
		on      bool // whether the client has the signal on
		answers bool // whether the node says that it leads
		want    []cluster.Tick
	}{
		{"it says that it leads", true, true, []cluster.Tick{1, 101, 301, 701, 1501, 2301, 3101}},
		{"it says nothing", true, false, []cluster.Tick{1, 51, 151, 351, 751, 1551, 2351}},
		{"nobody asks it", false, true, []cluster.Tick{1, 51, 101, 151, 201, 251, 301}},
	} {
		s := newScript(t, tc.name, groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: tc.on})
		s.play(line{1, "write", "1 write"})
		went := []cluster.Tick{1}
		for len(s.ops) > 0 && s.now < 5000 {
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

// TestRouter_ManyStopWaiting has a leader that answers every question and gets
// to no write, and callers that wait for 20 ticks, one that begins in each. So
// from tick 21 on one of them stops waiting in every tick, and there is still
// only one round of questions in each half of RetransmitTicks.
func TestRouter_ManyStopWaiting(t *testing.T) {
	s := newScript(t, "one in each tick", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
	var asked []cluster.Tick
	for s.now < 200 {
		s.now++
		if strings.Contains(s.does(s.router.Tick(s.now)), "1?") {
			asked = append(asked, s.now)
			s.happens("1 names 1")
		}
		s.happens("write")
		if s.now > 20 {
			s.router.drop(s.ops[0])
			s.ops = s.ops[1:]
		}
	}
	if want := []cluster.Tick{22, 48, 74, 100, 126, 152, 178}; !slices.Equal(asked, want) {
		t.Errorf("they are asked who leads at %v, want %v", asked, want)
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

// TestRouter_AnswersThatTakeLong has a node 2 that answers each question three
// rounds later, and names node 1, which never answers. That is no silence of
// the link, so it gives node 1 no more time.
func TestRouter_AnswersThatTakeLong(t *testing.T) {
	s := newScript(t, "late answers", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
	s.play(line{1, "write", "1 write"})
	var questions []cluster.Tick
	for told := false; !told && s.now < 400; {
		s.now++
		did := s.does(s.router.Tick(s.now))
		told = strings.Contains(did, "2? not 1")
		if strings.Contains(did, "?") {
			questions = append(questions, s.now)
		}
		if at := s.now - 30; slices.Contains(questions, at) {
			s.happens(fmt.Sprintf("2 names 1 %d", at))
		}
	}
	// The first answer comes at 56, and node 1 has owed one since 1.
	if want := cluster.Tick(56 + 10*(3+1+(56-1)/10)); s.now != want {
		t.Errorf("node 2 is told at %d that node 1 is not heard, want %d", s.now, want)
	}
}

// TestRouter_WaitsAsLongAsTheSilence reads in which round of questions a client
// says first, after the last silence, that it does not hear node 1. Each letter
// is a round: in an a node 2 answers and names node 1, and in a dot nobody
// answers. After the last letter node 2 answers them all. Node 1 has owed an
// answer since the write that began it, 25 ticks before the first round, and
// after each silence it has as long again as it has owed it, and three rounds.
// When it has had its time, another silence gives it none, and the client goes
// on saying it.
func TestRouter_WaitsAsLongAsTheSilence(t *testing.T) {
	silent := func(n int) string { return strings.Repeat(".", n) }
	for _, tc := range []struct {
		rounds string
		want   int
	}{
		{"a", 1 + 3 + 3},
		{silent(1) + "a", 2 + 4 + 3},
		{silent(10) + "a", 11 + 13 + 3},
		{"aa" + silent(10) + "a", 13 + 15 + 3},
		{silent(4) + "aa" + silent(2) + "a", 9 + 11 + 3}, // it was back for too short
		{silent(50) + "a", 51 + 50 + 3},
		{silent(60) + "a", 61 + 50 + 3},
		{"aaaaaaa" + silent(10) + "a", 18},
	} {
		s := newScript(t, tc.rounds, groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(line{1, "write", "1 write"}, line{1, "1 serves", "by 1"}, line{2, "write", "1 write h"})
		var says, want []int // the rounds after the last silence in which it does
		for n := range 4 {
			want = append(want, tc.want+n)
		}
		for round := 0; round < tc.want+3; {
			s.now++
			did := s.does(s.router.Tick(s.now))
			if strings.Contains(did, "given up") {
				s.happens("write")
			}
			if !strings.Contains(did, "?") {
				continue
			}
			round++
			if answered := round > len(tc.rounds) || tc.rounds[round-1] == 'a'; answered {
				s.happens("2 names 1")
				if strings.Contains(did, "2? not 1") && !strings.Contains(tc.rounds[min(round, len(tc.rounds)):], ".") {
					says = append(says, round)
				}
			}
		}
		if !slices.Equal(says, want) {
			t.Errorf("%s: the client says it in the rounds %v, want %v", tc.rounds, says, want)
		}
	}
}

// TestRouter_GoesOnFromOneOperationToTheNext has a client that does nothing for
// a while after each operation. Nobody answers in its first five seconds. After
// that node 2 does, and names node 1, which never answers, so every operation
// ends with no attempts left. An operation ends before node 1 has had its time,
// and the client has to say that it does not hear it in one of the next ones.
func TestRouter_GoesOnFromOneOperationToTheNext(t *testing.T) {
	for _, pause := range []cluster.Tick{1, 5, 15, 100, 3000} {
		s := newScript(t, fmt.Sprintf("a pause of %d ticks", pause), groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		ended, writes, told := cluster.Tick(0), 0, false
		for !told && s.now < 30_000 {
			s.now++
			did := s.does(s.router.Tick(s.now))
			told = strings.Contains(did, "2? not 1")
			if strings.Contains(did, "2?") && s.now > 500 {
				s.happens("2 names 1")
			}
			if strings.Contains(did, "given up") {
				ended = s.now
			}
			if len(s.ops) == 0 && s.now >= ended+pause {
				s.happens("write")
				writes++
			}
		}
		if !told || writes > 5 {
			t.Errorf("%s: it says that it does not hear node 1: %t, in operation %d, want 5 at most", s.name, told, writes)
		}
	}
}

// TestRouter_WhatANodeOwes has a node 1 that answers for a while and then falls
// silent, and a node 2 that answers every question from some tick on. Node 1
// gets as long again as it has owed an answer by the first one of them, which
// is since the last thing that is known to have got there, and twice as long as
// its last answer took, or the last write that node 2 served when that took
// longer. The answer to an earlier client, with an id that this one has not
// reached, says nothing of any of that.
func TestRouter_WhatANodeOwes(t *testing.T) {
	for _, tc := range []struct {
		name  string
		lines []line
		from  cluster.Tick // node 2 answers the questions from then on
		owes  cluster.Tick // since when node 1 owes an answer
		took  cluster.Tick // and how long the one that counts took
	}{
		// The link of the client goes down with the answer to its write on the way.
		// It is idle then, and writes again.
		{"nobody answers the last question", []line{
			{1, "write", "1 write"}, {26, "", "1?, 2?"}, {27, "1 serves", "by 1"}, {227, "write", "1 write"},
		}, 228, 1, 26},
		{"node 2 answers the second question after that", []line{
			{1, "write", "1 write"}, {26, "", "1?, 2?"}, {27, "1 serves", "by 1"}, {227, "write", "1 write"},
		}, 238, 1, 26},
		{"node 2 answers an earlier client", []line{
			{1, "write", "1 write"}, {26, "", "1?, 2?"}, {27, "1 serves", "by 1"}, {100, "2 names 1 5000", ""}, {227, "write", "1 write"},
		}, 228, 1, 26},
		// The link goes down with a write on its way, and the connection that brings
		// the answer of node 1 works again before the one that takes the questions.
		{"no answer comes", []line{
			{1, "write", "1 write"}, {1, "1 serves", "by 1"}, {2, "write", "1 write h"}, {2, "write 2", "1 write h"},
		}, 157, 2, 0},
		{"an old answer comes first", []line{
			{1, "write", "1 write"}, {1, "1 serves", "by 1"}, {2, "write", "1 write h"}, {2, "write 2", "1 write h"}, {27, "", "1? h, 2?"},
			{37, "", "1?, 2?"}, {47, "", "1?, 2?"}, {52, "", "1 write, 1 write"}, {57, "", "1?, 2?"}, {58, "1 serves 2", ""},
		}, 157, 2, 56},
		// Node 1 answers all that it got, and one answer passes another one.
		{"the last answer is to the last request", []line{
			{1, "write", "1 write"}, {20, "search", "1 search"}, {20, "1 serves 1", "by 1"}, {25, "1 serves 2", "by 1"}, {425, "write", "1 write"},
		}, 450, 425, 5},
		{"the last answer is to the one before", []line{
			{1, "write", "1 write"}, {20, "search", "1 search"}, {20, "1 serves 2", "by 1"}, {25, "1 serves 1", "by 1"}, {425, "write", "1 write"},
		}, 450, 425, 24},
		{"and it comes after it began to owe another one", []line{
			{1, "write", "1 write"}, {20, "search", "1 search"}, {20, "1 serves 2", "by 1"}, {22, "write", "1 write h"}, {25, "1 serves 1", "by 1"},
		}, 47, 22, 24},
		// Its connection was closed in the rest, and the answer came over a new one.
		{"node 1 answers after a rest", []line{
			{1, "write", "1 write"}, {26, "", "1?, 2?"}, {27, "1 serves", "by 1"}, {627, "write", "1 write"}, {627, "1 serves", "by 1"}, {628, "write", "1 write h"},
		}, 659, 628, 0},
		{"node 1 answers an earlier client", []line{{1, "write", "1 write"}, {5, "1 names 1 5000", ""}}, 26, 1, 0},
		// Node 2 led, with a lot to do, and now node 1 does.
		{"node 2 served the last write", []line{
			{1, "write", "1 write"}, {1, "1 sends to 2", "2 write"}, {26, "", "1? h, 2?"}, {26, "2 names 2", ""}, {50, "2 serves", "by 2"},
			{61, "write", "2 write h"}, {61, "2 sends to 1", "1 write"},
		}, 86, 26, 49},
		{"node 2 serves one more while the round is out", []line{
			{1, "write", "1 write"}, {1, "1 sends to 2", "2 write"}, {26, "", "1? h, 2?"}, {26, "1 names 1", "1 write h"},
			{51, "", "1? h, 2?"}, {51, "2 names 1", ""}, {55, "2 serves 1", ""},
		}, 51, 26, 54},
		{"node 1 answers an earlier client, and owes nothing", []line{
			{1, "write", "1 write"}, {1, "1 serves", "by 1"}, {100, "1 names 1 5000", ""}, {127, "write", "1 write h"},
		}, 152, 127, 0},
	} {
		s := newScript(t, tc.name, groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(tc.lines...)
		if told, want := s.toldOf1(tc.from), tc.from+10*(3+1+(tc.from-tc.owes)/10+2*tc.took/10); told != want {
			t.Errorf("%s: node 2 is told at %d that node 1 is not heard, want %d", tc.name, told, want)
		}
	}
}

// toldOf1 goes on until the client says that it does not hear node 1, and
// returns when that is. Node 2 answers the questions from some tick on, and an
// operation that is given up begins again.
func (s *script) toldOf1(from cluster.Tick) cluster.Tick {
	for s.now < from+2000 {
		s.now++
		did := s.does(s.router.Tick(s.now))
		if strings.Contains(did, "2? not 1") {
			break
		}
		if strings.Contains(did, "given up") {
			s.happens("write")
		}
		if strings.Contains(did, "2?") && s.now >= from {
			s.happens("2 names 1")
		}
	}
	return s.now
}

// TestRouter_AfterARest has node 1 serve a write and owe the answer to a
// question, or nothing, and a client that does nothing for a while then. The
// link can have been down in that time, so node 1 has as long to come back as
// it has owed the answer by the next operation. When nothing went out to it for
// five seconds, what it owed is old news, but its connection can be closed
// then, and after half a minute it is. Its answer to the write took 26 ticks,
// which is five rounds more, and that is old news after a minute.
func TestRouter_AfterARest(t *testing.T) {
	for _, tc := range []struct {
		rest   cluster.Tick
		owes   bool
		misses cluster.Tick // how many rounds node 1 can miss after it
	}{
		{8, true, 3 + 5 + 4}, {18, true, 3 + 5 + 5}, {100, true, 3 + 5 + 13}, {400, true, 3 + 5 + 43}, {499, true, 3 + 5 + 50},
		{500, true, 3 + 5 + 11}, {3000, true, 3 + 5 + 11}, {5999, true, 3 + 5 + 11}, {6000, true, 3 + 11},
		{8, false, 3 + 5 + 1}, {100, false, 3 + 5 + 1}, {500, false, 3 + 5 + 1}, {2999, false, 3 + 5 + 1}, {3000, false, 3 + 5 + 11},
	} {
		again := "1 write"
		if tc.rest < 50 {
			again += " h"
		}
		s := newScript(t, fmt.Sprintf("a rest of %d ticks, and node 1 owes an answer: %t", tc.rest, tc.owes), groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(line{1, "write", "1 write"}, line{26, "", "1?, 2?"}, line{26, "2 names 1", ""}, line{27, "1 serves", "by 1"})
		if !tc.owes {
			s.happens("1 names 0")
		}
		s.play(line{27 + tc.rest, "write", again})
		first := 28 + tc.rest // the first question after it
		if told, want := s.toldOf1(first), first+10*tc.misses; told != want {
			t.Errorf("%s: node 2 is told at %d that node 1 is not heard, want %d", s.name, told, want)
		}
	}
}

// TestRouter_AConnectionToOpen has a node 1 that the client never heard. TCP
// needs a second to send the first packet of a connection again, and node 1 has
// that time from when the write went out to it, whenever node 2 answers first.
// When it has owed an answer for longer than half of that, it has as long again
// as always.
func TestRouter_AConnectionToOpen(t *testing.T) {
	for _, tc := range []struct{ from, misses cluster.Tick }{{26, 3 + 1 + 8}, {46, 3 + 1 + 6}, {56, 3 + 1 + 5}, {66, 3 + 1 + 6}, {96, 3 + 1 + 9}} {
		s := newScript(t, fmt.Sprintf("node 2 answers from %d on", tc.from), groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.play(line{1, "write", "1 write"})
		if told, want := s.toldOf1(tc.from), tc.from+10*tc.misses; told != want {
			t.Errorf("%s: it is told at %d that node 1 is not heard, want %d", s.name, told, want)
		}
	}
}

// TestRouter_ALinkThatFailsNowAndThen has a mute leader, and a client whose own
// link fails for a moment every second, so each time there is a silence. Node 1
// gets its time anew after each of them, but no more than longestReturn rounds
// in all, whether the client rests between its operations or not. When it does,
// the last round of an operation is not counted, and two end in that time.
func TestRouter_ALinkThatFailsNowAndThen(t *testing.T) {
	for rest, want := range map[cluster.Tick]int{0: missedRounds + longestReturn, 5: missedRounds + longestReturn + 2} {
		s := newScript(t, "a silence now and then", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		if got := s.missesAll(rest, 0); got != want {
			t.Errorf("with a rest of %d ticks after each operation: node 2 is told at %d that node 1 is not heard, after %d rounds that it answered, want %d", rest, s.now, got, want)
		}
	}
}

// missesAll has node 2 answer seven of every ten rounds of questions, and node
// 1 none, until the client says that it does not hear node 1, or for that many
// rounds when it is not zero. It returns how many rounds node 2 answered. Each
// operation is given up after three attempts, and begins again after a rest.
func (s *script) missesAll(rest cluster.Tick, most int) int {
	begin := func() {
		s.happens("write")
		for _, o := range s.router.ops {
			o.attemptsLeft = 2
		}
	}
	s.play(line{1, "write", "1 write"}, line{1, "1 serves", "by 1"}, line{2, "", ""})
	begin()
	again, answered := cluster.Tick(0), 0
	for round := 0; s.now < 5000 && (most == 0 || answered < most); {
		s.now++
		did := s.does(s.router.Tick(s.now))
		if strings.Contains(did, "2? not 1") {
			break
		}
		if strings.Contains(did, "given up") {
			again = s.now + rest
		}
		if again != 0 && s.now >= again {
			begin()
			again = 0
		}
		if strings.Contains(did, "2?") {
			if round++; round%10 > 2 {
				s.happens("2 names 1")
				answered++
			}
		}
	}
	return answered
}

// TestRouter_StillDoesNotHearIt has node 1 given up in an operation that node 2
// serves. In the next one node 2 names node 1, and is told at the next question
// that the client does not hear it.
func TestRouter_StillDoesNotHearIt(t *testing.T) {
	s := newScript(t, "the next operation", groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
	s.play(line{1, "write", "1 write"})
	at := s.toldOf1(26)
	s.play(line{at, "2 names 2", "2 write h"}, line{at, "2 serves", "by 2"}, line{at + 1, "write", "2 write h"}, line{at + 26, "", "1?, 2? h"}, line{at + 26, "2 names 1", ""},
		line{at + 36, "", "1?, 2? not 1 h"})
}

// TestRouter_WhatItMissedIsOldNews has node 1 miss nearly as many rounds as it
// can in all. After that it either answers once, or nothing goes out to it for
// five seconds. What it misses then is counted from zero.
func TestRouter_WhatItMissedIsOldNews(t *testing.T) {
	for _, answers := range []bool{true, false} {
		s := newScript(t, fmt.Sprintf("node 1 answers: %t", answers), groupsOf([]cluster.NodeID{1, 2}), RouterOptions{ServiceHealth: true})
		s.missesAll(0, missedRounds+longestReturn-1)
		for len(s.ops) > 0 {
			s.now++
			s.does(s.router.Tick(s.now))
		}
		rest, misses := 600, cluster.Tick(3+11) // its connection can be closed then
		if answers {
			s.happens("1 names 0")
			rest, misses = 10, 3+1+1 // and its answer took half a round or more
		}
		for range rest {
			s.now++
			s.does(s.router.Tick(s.now))
		}
		s.happens("write")
		first := s.now + 1 // the question of the next tick
		if told, want := s.toldOf1(first), first+10*misses; told != want {
			t.Errorf("%s: node 2 is told at %d that node 1 is not heard, want %d", s.name, told, want)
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
