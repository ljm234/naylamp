package naylamp

import (
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
	"naylamp/engine/raft"
)

// This file is the simulation of the service-health signal: a leader that its
// clients do not hear, while it keeps its majority, has to give its place to a
// node that they hear, and a leader that is healthy has to stay.
//
// Between the machines of one room a message takes much less than a tick. So
// the client, the leader and its peers can be in the same moment of their
// clocks in every round of the client, and what falls badly in one falls badly
// in all of them. That is why a message takes one millisecond here and a tick
// ten of them, and why a client begins at any millisecond of an election
// timeout.

// timeoutMillis is the election timeout of a node, in milliseconds.
const timeoutMillis = 100

// clock says when a process ticks: every so many milliseconds, from an offset.
type clock struct{ every, offset cluster.Tick }

func (c clock) ticks(now cluster.Tick) bool { return now%c.every == c.offset }

// caller runs one operation of a client again and again, each one so many
// milliseconds after the last one was served, or after it stopped waiting for
// it.
type caller struct {
	begin func() (uint64, error)
	pause cluster.Tick
	waits cluster.Tick // for how long it waits for each one, or zero for as long as it takes
	off   bool         // it begins no other one
	op    uint64
	began cluster.Tick
	next  cluster.Tick
	first cluster.Tick // when it was served for the first time, or zero
	last  cluster.Tick // and for the last time
	times int
}

// client is a router and its callers.
type client struct {
	id      cluster.NodeID
	host    *RouterHost
	clock   clock
	callers []*caller

	// late is how many milliseconds more an answer takes, or nil when it is none.
	// The answers can pass one another.
	late  func(from cluster.NodeID, resp ClientResponse) cluster.Tick
	onWay []lateFrame

	// ways has the two ways of the connection with each node, by who sends, and is
	// nil when a link that is down loses what goes over it.
	ways map[way]*stream
}

type way struct{ from, to cluster.NodeID }

// stream is one way of a connection, as TCP has it. What goes out while the
// link is down stays there. It goes out again after 200 milliseconds, and then
// each time after twice as long, until the link is up in that moment and all of
// it arrives. After five seconds the connection is closed, and what it had is
// lost. One over which nothing went for half a minute is closed too. What goes
// out when there is no connection goes out again every second.
type stream struct {
	down   bool
	held   [][]byte
	arrive func(data []byte)
	since  cluster.Tick // when the first of it went out
	wait   cluster.Tick
	next   cluster.Tick // when it goes out again
	used   cluster.Tick // when something went over the connection last, or zero when there is none
}

func (s *stream) send(now cluster.Tick, data []byte) {
	switch {
	case len(s.held) > 0:
		s.held = append(s.held, data)
	case s.down:
		s.held, s.since, s.wait = [][]byte{data}, now, 200
		if now-s.used > 30_000 {
			s.used = 0
		}
		if s.used == 0 {
			s.wait = 1000
		}
		s.next = now + s.wait
	default:
		s.used = now
		s.arrive(data)
	}
}

func (s *stream) pass(now cluster.Tick) {
	if len(s.held) == 0 || now < s.next {
		return
	}
	held := s.held
	switch {
	case !s.down:
		s.held, s.used = nil, now
		for _, data := range held {
			s.arrive(data)
		}
	case s.used == 0:
		s.next = now + s.wait
	case now >= s.since+5000:
		s.held, s.used = nil, 0
	default:
		s.wait *= 2
		s.next = now + s.wait
	}
}

// wire is the transport of a client whose connections are streams.
type wire struct {
	cluster.Transport
	room   *room
	client *client
}

func (w wire) Send(to cluster.NodeID, data []byte) error {
	w.client.ways[way{w.client.id, to}].send(w.room.now, slices.Clone(data))
	return nil
}

// link is for the two ways between a client and a node: whether each is down.
func (c *client) link(node cluster.NodeID, fromNode, toNode bool) {
	c.ways[way{node, c.id}].down, c.ways[way{c.id, node}].down = fromNode, toNode
}

type lateFrame struct {
	at   cluster.Tick
	from cluster.NodeID
	data []byte
}

func (c *client) writes(id uint64, pause cluster.Tick) *caller {
	return c.calls(pause, func() (uint64, error) { return c.host.Upsert(id, []float32{1, 0, 0}) })
}

func (c *client) searches(pause cluster.Tick) *caller {
	return c.calls(pause, func() (uint64, error) { return c.host.Search([]float32{1, 0, 0}, 1) })
}

func (c *client) calls(pause cluster.Tick, begin func() (uint64, error)) *caller {
	j := &caller{begin: begin, pause: pause}
	c.callers = append(c.callers, j)
	return j
}

// plan is what a room is like. Its zero value is a group of three nodes with
// one clock for all, and the signal on in the nodes and in the clients.
type plan struct {
	size     int          // the nodes of each group
	shards   int          // the groups
	more     int          // the milliseconds that pass once there are leaders
	delay    cluster.Tick // the milliseconds that a message takes at most
	paces    bool         // whether each clock ticks every 8 to 12 ms, and not every 10
	noNodes  bool         // whether the nodes have the signal off
	noClient bool         // whether the clients have it off
	tcp      bool         // whether the clients have connections like the ones of TCP
	takes    cluster.Tick // the milliseconds that a node takes for each request of a client, one after another
}

// inbox is what the clients have sent to a node that takes some time for each
// request. To say who leads takes it none.
type inbox struct {
	handle   cluster.Handler
	frames   []lateFrame
	next     cluster.Tick // when it can go on with the next one
	requests int          // how many it has got
}

func (r *room) inbox(id cluster.NodeID) func(cluster.Handler) cluster.Transport {
	in := &inbox{}
	r.inboxes[id] = in
	return func(h cluster.Handler) cluster.Transport {
		in.handle = h
		return r.endpoint(id)(func(from cluster.NodeID, data []byte) {
			if r.plan.takes == 0 || from <= routerID {
				h(from, data)
				return
			}
			in.frames = append(in.frames, lateFrame{from: from, data: slices.Clone(data)})
		})
	}
}

func (in *inbox) pass(now, takes cluster.Tick) {
	for len(in.frames) > 0 && now >= in.next {
		f := in.frames[0]
		in.frames = in.frames[1:]
		in.handle(f.from, f.data)
		env, _ := cluster.DecodeMessage(f.data)
		if req, err := DecodeClientRequest(env); err != nil || req.Op != ReqLeader {
			in.requests, in.next = in.requests+1, now+takes
		}
	}
}

// room is some groups that have a leader, and their clients.
type room struct {
	t       *testing.T
	seed    uint64
	plan    plan
	rng     *rand.Rand
	dir     string
	net     *cluster.SimNet // one tick of it is a millisecond
	groups  []cluster.Config
	nodes   []cluster.NodeID // of the first group
	clocks  map[cluster.NodeID]clock
	hosts   map[cluster.NodeID]*Host
	stopped map[cluster.NodeID]bool
	inboxes map[cluster.NodeID]*inbox
	lead    cluster.NodeID // of the first group, when the room was opened
	clients []*client
	lastID  cluster.NodeID // of a client
	now     cluster.Tick
}

func openRoom(t *testing.T, seed uint64, p plan) *room {
	t.Helper()
	if p.size == 0 {
		p.size = 3
	}
	p.shards, p.delay = max(p.shards, 1), max(p.delay, 1)
	r := &room{t: t, seed: seed, plan: p, rng: testRNG(seed), dir: t.TempDir(), lastID: routerID,
		net:    cluster.NewSimNet(seed, cluster.SimConfig{MinLatency: 1, MaxLatency: p.delay}),
		clocks: map[cluster.NodeID]clock{}, hosts: map[cluster.NodeID]*Host{}, stopped: map[cluster.NodeID]bool{}, inboxes: map[cluster.NodeID]*inbox{}}
	id := cluster.NodeID(0)
	for range p.shards {
		var g cluster.Config
		for range p.size {
			id++
			g.Nodes = append(g.Nodes, cluster.NodeAddr{ID: id})
		}
		r.groups = append(r.groups, g)
	}
	r.nodes = r.groups[0].IDs()
	for _, g := range r.groups {
		for _, id := range g.IDs() {
			r.clocks[id] = r.clock()
			disk := faultio.NewDisk()
			disk.SkipRealSync()
			node, err := OpenNode(filepath.Join(r.dir, fmt.Sprint(id)), id, g, 3, testRNG(r.rng.Uint64()), NodeOptions{ServiceHealth: !p.noNodes, Opener: disk.Opener()})
			if err != nil {
				t.Fatalf("seed %d: open %d: %v", seed, id, err)
			}
			if r.hosts[id], err = NewHost(node, r.inbox(id)); err != nil {
				t.Fatalf("seed %d: host %d: %v", seed, id, err)
			}
		}
	}
	for shard := range r.groups {
		r.until(60_000, fmt.Sprintf("shard %d has a leader", shard), func() bool { return r.leader(shard) != cluster.None })
	}
	r.lead = r.leader(0)
	r.pass(10*timeoutMillis + p.more)
	return r
}

// clock draws one for a process.
func (r *room) clock() clock {
	every := cluster.Tick(10)
	if r.plan.paces {
		every = cluster.Tick(8 + r.rng.Uint64N(5))
	}
	return clock{every, cluster.Tick(r.rng.Uint64N(uint64(every)))}
}

func (r *room) endpoint(id cluster.NodeID) func(cluster.Handler) cluster.Transport {
	return func(h cluster.Handler) cluster.Transport {
		tr, err := r.net.Endpoint(id, h)
		if err != nil {
			r.t.Fatalf("seed %d: endpoint %d: %v", r.seed, id, err)
		}
		return tr
	}
}

// client begins a client now, which has no callers yet.
func (r *room) client() *client {
	r.t.Helper()
	r.lastID++
	c := &client{id: r.lastID, clock: r.clock()}
	router, err := NewRouterWithOptions(c.id, cluster.ShardMap{Groups: r.groups}, RouterOptions{ServiceHealth: !r.plan.noClient})
	if err != nil {
		r.t.Fatalf("seed %d: router: %v", r.seed, err)
	}
	if r.plan.tcp {
		c.ways = map[way]*stream{}
	}
	var deliver cluster.Handler
	c.host, err = NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		deliver = h
		var tr cluster.Transport
		defer func() {
			for _, id := range r.nodes {
				if r.plan.tcp {
					c.ways[way{c.id, id}] = &stream{arrive: func(data []byte) { _ = tr.Send(id, data) }}
					c.ways[way{id, c.id}] = &stream{arrive: func(data []byte) { deliver(id, data) }}
				}
			}
		}()
		tr = r.endpoint(c.id)(func(from cluster.NodeID, data []byte) {
			if r.plan.tcp {
				c.ways[way{from, c.id}].send(r.now, slices.Clone(data))
				return
			}
			if c.late != nil {
				env, _ := cluster.DecodeMessage(data)
				if resp, derr := DecodeClientResponse(env); derr == nil {
					c.onWay = append(c.onWay, lateFrame{r.now + c.late(from, resp), from, data})
				}
				return
			}
			deliver(from, data)
		})
		if r.plan.tcp {
			return wire{tr, r, c}
		}
		return tr
	})
	if err == nil {
		err = c.host.Tick(1 + r.now/c.clock.every)
	}
	if err != nil {
		r.t.Fatalf("seed %d: client %d: %v", r.seed, c.id, err)
	}
	r.clients = append(r.clients, c)
	return c
}

// pass lets some milliseconds pass. In each, the messages that are due arrive,
// then the clocks that are due tick, and then each caller has its turn.
func (r *room) pass(millis int) {
	r.t.Helper()
	fail := func(who cluster.NodeID, err error) {
		if err != nil {
			r.t.Fatalf("seed %d, at %d ms: process %d: %v", r.seed, r.now, who, err)
		}
	}
	for range millis {
		r.now++
		r.net.Tick()
		for _, g := range r.groups {
			for _, id := range g.IDs() {
				r.inboxes[id].pass(r.now, r.plan.takes)
				if !r.stopped[id] && r.clocks[id].ticks(r.now) {
					fail(id, r.hosts[id].Tick())
				}
			}
		}
		for _, c := range r.clients {
			if c.ways != nil {
				for _, id := range r.nodes {
					c.ways[way{c.id, id}].pass(r.now)
					c.ways[way{id, c.id}].pass(r.now)
				}
			}
			for i := 0; i < len(c.onWay); {
				if f := c.onWay[i]; f.at <= r.now {
					c.onWay = slices.Delete(c.onWay, i, i+1)
					c.host.deliver(f.from, f.data)
				} else {
					i++
				}
			}
			if c.clock.ticks(r.now) {
				fail(c.id, c.host.Tick(1+r.now/c.clock.every))
			}
			for _, j := range c.callers {
				if j.op != 0 {
					res, ended := c.host.Result(j.op)
					if !ended && (j.waits == 0 || r.now < j.began+j.waits) {
						continue
					}
					if !ended {
						c.host.router.drop(j.op) // as Wait does
						j.next = r.now + j.pause
					}
					j.op = 0
					if ended && res.Status == StatusOK && !res.Exhausted {
						j.last, j.next, j.times = r.now, r.now+j.pause, j.times+1
						if j.first == 0 {
							j.first = r.now
						}
					}
				}
				if !j.off && r.now >= j.next {
					var err error
					j.op, err = j.begin()
					j.began = r.now
					fail(c.id, err)
				}
			}
		}
	}
}

// until lets the time pass until something is so, and returns how many
// milliseconds it took. The test fails when it is not so within that many.
func (r *room) until(millis int, what string, so func() bool) int {
	r.t.Helper()
	for took := 0; ; took++ {
		if so() {
			return took
		}
		if took == millis {
			r.t.Fatalf("seed %d: in %d ms it is not so that %s", r.seed, millis, what)
		}
		r.pass(1)
	}
}

// leader is the node that leads a shard, at the highest term if there are two,
// or none.
func (r *room) leader(shard int) cluster.NodeID {
	lead, term := cluster.None, uint64(0)
	for _, id := range r.groups[shard].IDs() {
		if st := r.hosts[id].Consensus(); !r.stopped[id] && st.Role == raft.RoleLeader && st.Term > term {
			lead, term = id, st.Term
		}
	}
	return lead
}

// leads reports whether the leader that the room was opened with still leads.
func (r *room) leads() bool { return r.hosts[r.lead].Role() == raft.RoleLeader }

// cutOff drops what a node sends to its peers, what they send to it, or both.
func (r *room) cutOff(id cluster.NodeID, out, in bool) {
	for _, peer := range r.nodes {
		if peer != id && out {
			r.net.DropsByEdge(id, peer)
		}
		if peer != id && in {
			r.net.DropsByEdge(peer, id)
		}
	}
}

// stop stops a node, and nothing that it sent arrives any more.
func (r *room) stop(id cluster.NodeID) {
	r.stopped[id] = true
	r.cutOff(id, true, true)
	for _, c := range r.clients {
		r.net.DropsByEdge(id, c.id)
		r.net.DropsByEdge(c.id, id)
	}
}

// heal has every link of the first group work, and every node of it run.
func (r *room) heal() {
	for _, a := range r.nodes {
		r.stopped[a] = false
		for _, b := range r.nodes {
			r.net.RestoreEdge(a, b)
		}
		for _, c := range r.clients {
			r.net.RestoreEdge(a, c.id)
			r.net.RestoreEdge(c.id, a)
		}
	}
}

// close ends a room. Before, it mends what is broken and no client writes any
// more, and the replicas have to agree.
func (r *room) close() {
	r.t.Helper()
	r.heal()
	for _, c := range r.clients {
		for _, j := range c.callers {
			j.off = true
		}
	}
	r.until(10_000, "the replicas agree", func() bool { return r.leader(0) != cluster.None && hostsConverged(r.hosts, r.nodes) })
	for id, h := range r.hosts {
		if err := h.Err(); err != nil {
			r.t.Fatalf("seed %d: node %d: %v", r.seed, id, err)
		}
		_ = h.Close()
	}
	r.net.Close()
	_ = os.RemoveAll(r.dir) // and not at the end of the test, which has many
}

// reachSeeds is how many seeds a test of this signal runs: whole, or short with
// -short, or as many as NAYLAMP_REACH_SEEDS says.
func reachSeeds(t *testing.T, whole, short uint64) uint64 {
	t.Helper()
	env := os.Getenv("NAYLAMP_REACH_SEEDS")
	switch {
	case env != "":
		v, err := strconv.ParseUint(env, 10, 32)
		if err != nil || v < 1 {
			t.Fatalf("NAYLAMP_REACH_SEEDS=%q invalid", env)
		}
		return v
	case testing.Short():
		return short
	}
	return whole
}

// spread is some times in milliseconds, for a line that says how they are.
type spread []int

func (s spread) String() string {
	if len(s) == 0 {
		return "none"
	}
	slices.Sort(s)
	return fmt.Sprintf("%d ms in half of them, %d in nine of ten and %d at most", s[len(s)/2], s[9*len(s)/10], s[len(s)-1])
}

// TestServiceHealthDST_MuteLeaderAtEveryMoment has a leader whose answers stop
// reaching a client that it has served, or never reach one that begins. It has
// to step down at its own term because of that, and soon, and one of the others
// has to serve the client. One that begins gives the leader the time to open
// their connection, so it takes longer. Every other client has ten callers, so
// some node answers it all the time.
func TestServiceHealthDST_MuteLeaderAtEveryMoment(t *testing.T) {
	for _, tc := range []struct {
		name               string
		knows              bool // whether the client has heard the leader before
		leavesIn, servedIn int  // milliseconds
	}{{"that the leader has served", true, 1200, 1500}, {"that begin", false, 1800, 2100}} {
		var left, served spread
		for seed := uint64(1); seed <= reachSeeds(t, 10, 1); seed++ {
			for begins := range timeoutMillis {
				r := openRoom(t, seed, plan{more: begins})
				c := r.client()
				w := c.writes(1, 0)
				for n := range 9 * (begins % 2) {
					c.writes(2, cluster.Tick(10*n))
				}
				if tc.knows {
					r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
				}
				r.net.DropsByEdge(r.lead, c.id)
				began, term := r.now, r.hosts[r.lead].Consensus().Term
				left = append(left, r.until(tc.leavesIn, "the mute leader steps down", func() bool { return !r.leads() }))
				if st := r.hosts[r.lead].Consensus(); st.Lost != raft.LostClient || st.Term != term {
					t.Fatalf("seed %d, clients %s, at %d ms: the leader of term %d leaves for %v at term %d, want for client and at its own", seed, tc.name, begins, term, st.Lost, st.Term)
				}
				r.until(tc.servedIn, "the client is served", func() bool { return w.last > began })
				served = append(served, int(w.last-began)) //nolint:gosec // a time of the test
				r.close()
			}
		}
		t.Logf("%d clients %s: the leader left in %v; the client was served in %v", len(left), tc.name, left, served)
	}
}

// TestServiceHealthDST_WhenAMuteLeaderLeaves has the four faults between a
// client and the nodes, with both halves of the signal on, as in a deployment,
// and then with one of them or none. A leader has to leave only when a peer can
// serve the client in its place: it is the only node that the client does not
// hear. A message takes from one to fifty milliseconds.
func TestServiceHealthDST_WhenAMuteLeaderLeaves(t *testing.T) {
	const leavesIn, staysFor = 2000, 10_000 // milliseconds
	for _, tc := range []struct {
		name     string
		all      bool // the fault is between the client and every node, and not only the leader
		bothWays bool // the nodes do not hear the client either
		plan     plan
		leaves   bool
	}{
		{"the client does not hear the leader", false, false, plan{}, true},
		{"the client and the leader do not hear each other", false, true, plan{}, true},
		{"the client hears no node", true, false, plan{}, false},
		{"the client and the nodes do not hear each other", true, true, plan{}, false},
		{"the client has the signal off", false, false, plan{noClient: true}, false},
		{"the nodes have it off", false, false, plan{noNodes: true}, false},
		{"nobody has it on", false, false, plan{noNodes: true, noClient: true}, false},
	} {
		var left, served spread
		for seed := uint64(1); seed <= reachSeeds(t, 30, 3); seed++ {
			p := tc.plan
			p.delay, p.more = 50, int(seed%timeoutMillis)
			r := openRoom(t, seed, p)
			c := r.client()
			for _, id := range r.nodes {
				if id == r.lead || tc.all {
					r.net.DropsByEdge(id, c.id)
					if tc.bothWays {
						r.net.DropsByEdge(c.id, id)
					}
				}
			}
			w := c.writes(1, 0)
			if tc.leaves {
				left = append(left, r.until(leavesIn, tc.name+", and the leader steps down", func() bool { return !r.leads() }))
				served = append(served, left[len(left)-1]+r.until(leavesIn, tc.name+", and it is served", func() bool { return w.first != 0 }))
			} else if r.pass(staysFor); !r.leads() || w.first != 0 {
				t.Fatalf("%s, seed %d: the leader stays: %t, and the client is served: %t; want only the first", tc.name, seed, r.leads(), w.first != 0)
			}
			r.close()
		}
		if tc.leaves {
			t.Logf("%s: the leader left in %v; the client was served in %v", tc.name, left, served)
		} else {
			t.Logf("%s: the leader stayed for %d ms", tc.name, staysFor)
		}
	}
}

// TestServiceHealthDST_ManyClients has many clients, which begin at moments of
// their own. When none hears the leader it has to leave as soon as it does with
// one. When some other client does hear it, and asks it three times a second,
// it has to stay for that one, also when the clocks do not go at one pace. It
// stays too when the ones that do not hear it hear no other node either,
// because none could serve them.
func TestServiceHealthDST_ManyClients(t *testing.T) {
	const (
		many     = 100
		within   = 1500 // milliseconds in which they begin
		leavesIn = 1800 // after the first of them began
		servedIn = 2300 // each of them, after it began
		staysFor = 6000
	)
	for _, tc := range []struct {
		name   string
		muted  int          // clients that do not hear the leader
		more   int          // clients that do
		pause  cluster.Tick // of the ones that do
		late   cluster.Tick // how long their writes take
		deaf   bool         // the first ones hear no other node either
		leaves bool
	}{
		{"nobody hears the leader", many, 0, 0, 0, false, true},
		{"one client hears it, and asks it three times a second", many, 1, 330, 0, false, false},
		{"one client hears it, and its writes take long", many, 1, 10, 1500, false, false},
		{"one client does not", 1, many, 100, 0, false, false},
		{"they hear no node", many, 0, 0, 0, true, false},
	} {
		var left, served spread
		for seed := uint64(1); seed <= min(reachSeeds(t, 5, 1), 150); seed++ { // a hundred clients take long
			r := openRoom(t, seed, plan{more: int(seed*37) % timeoutMillis, paces: !tc.leaves && seed%2 == 0})
			for range tc.more {
				c := r.client()
				c.late = func(_ cluster.NodeID, resp ClientResponse) cluster.Tick {
					if resp.Status == StatusOK {
						return tc.late
					}
					return 0
				}
				c.writes(1, tc.pause)
			}
			r.pass(600)
			begins := make([]int, staysFor) // how many begin in each millisecond
			begins[0] = 1
			for range tc.muted - 1 {
				begins[r.rng.IntN(within)]++
			}
			type one struct {
				began cluster.Tick
				w     *caller
			}
			var muted []one
			gone := -1
			for ms, n := range begins {
				for range n {
					c := r.client()
					for _, id := range r.nodes {
						if id == r.lead || tc.deaf {
							r.net.DropsByEdge(id, c.id)
						}
					}
					muted = append(muted, one{r.now, c.writes(1, 100_000)})
				}
				r.pass(1)
				if gone < 0 && !r.leads() {
					gone = ms
				}
			}
			if tc.leaves != (gone >= 0) || gone > leavesIn {
				t.Fatalf("%s, seed %d: the leader leaves after %d ms, where less than zero is never; want that it leaves: %t, and in %d at most", tc.name, seed, gone, tc.leaves, leavesIn)
			}
			left = append(left, gone)
			for _, m := range muted {
				took := int(m.w.first) - int(m.began) //nolint:gosec // times of the test
				if tc.leaves != (m.w.first != 0) || took > servedIn {
					t.Fatalf("%s, seed %d: one that began at %d is served at %d, where 0 is never; want that it is served: %t, and in %d ms at most", tc.name, seed, m.began, m.w.first, tc.leaves, servedIn)
				}
				served = append(served, took)
			}
			r.close()
		}
		if tc.leaves {
			t.Logf("%s: with %d of them the leader left in %v; they were served in %v", tc.name, many, left, served)
		} else {
			t.Logf("%s: the leader stayed for %d ms", tc.name, staysFor)
		}
	}
}

// breaks draws what a client and the nodes of its group hear of each other: the
// answers of a node do not arrive, or the requests to it, or it is cut off from
// its peers, or it is stopped. A majority always hears itself. It returns what
// is broken, and whether some node of the majority hears a client that hears
// it.
func (r *room) breaks(rng *rand.Rand) (what string, can bool) {
	var said []string
	whole := map[cluster.NodeID]bool{}
	left := len(r.nodes)
	for _, id := range r.nodes {
		luck := rng.IntN(12)
		whole[id] = luck > 2 || 2*(left-1) <= len(r.nodes)
		if whole[id] {
			continue
		}
		left--
		if luck == 0 {
			r.stop(id)
			said = append(said, fmt.Sprintf("node %d is stopped", id))
			continue
		}
		out, in := luck == 1 || rng.IntN(2) == 0, luck == 1
		in = in || !out
		r.cutOff(id, out, in)
		said = append(said, fmt.Sprintf("node %d is heard by its peers: %t, and hears them: %t", id, !out, !in))
	}
	for _, c := range r.clients {
		for _, id := range r.nodes {
			luck := rng.IntN(20)
			if id == r.leader(0) {
				luck = rng.IntN(10) // it is the one that is muted most
			}
			switch {
			case luck < 6:
				r.net.DropsByEdge(id, c.id)
				said = append(said, fmt.Sprintf("client %d does not hear node %d", c.id, id))
			case luck < 8:
				r.net.DropsByEdge(c.id, id)
				said = append(said, fmt.Sprintf("node %d does not hear client %d", id, c.id))
			default:
				can = can || whole[id]
			}
		}
	}
	return strings.Join(said, ", "), can
}

// TestServiceHealthDST_ServedWhileANodeCan breaks at random what a client and
// the nodes of its group hear of each other, in groups of two, three and five.
// While a node of the majority hears the client and the client hears that node,
// the lead has to come to one like it, and the client is served.
func TestServiceHealthDST_ServedWhileANodeCan(t *testing.T) {
	const servedIn = 30_000 // milliseconds
	var served spread
	for seed := uint64(1); seed <= 10*reachSeeds(t, 60, 10); seed++ {
		r := openRoom(t, seed, plan{size: []int{2, 3, 5}[seed%3], more: int(seed*37) % timeoutMillis})
		c := r.client()
		w := c.writes(1, cluster.Tick(20+r.rng.Uint64N(300)))
		if seed%9 > 2 { // one client of three has not been served before
			r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
		}
		broken, can := r.breaks(testRNG(seed + 1000))
		if can {
			from := r.now + 2 // what was on its way arrives in two milliseconds
			served = append(served, r.until(servedIn, "the client is served, and "+broken, func() bool { return w.last > from }))
		}
		r.close()
	}
	t.Logf("%d clients: served in %v", len(served), served)
}

// TestServiceHealthDST_ServedAsFaultsChange is the same with one client or
// several, which write or search, and faults that change several times, with
// the clocks at a pace of their own in one room of two. In the end somebody has
// to be served.
func TestServiceHealthDST_ServedAsFaultsChange(t *testing.T) {
	const servedIn = 30_000 // milliseconds
	var served spread
	for seed := uint64(1); seed <= 4*reachSeeds(t, 25, 4); seed++ {
		r := openRoom(t, seed, plan{size: []int{2, 3, 5}[seed%3], paces: seed%2 == 0})
		rng := testRNG(seed + 31_000)
		for k := range 1 + rng.IntN(4) {
			c := r.client()
			c.writes(uint64(k+1), []cluster.Tick{20, 100, 300, 1500}[rng.IntN(4)])
			if rng.IntN(2) == 0 {
				c.searches([]cluster.Tick{50, 200, 900}[rng.IntN(3)])
			}
		}
		for range rng.IntN(7) {
			r.breaks(rng)
			r.pass(rng.IntN(5000))
			r.heal()
			if rng.IntN(2) == 0 {
				r.pass(rng.IntN(3000))
			}
		}
		broken, can := r.breaks(rng)
		for ; !can; broken, can = r.breaks(rng) {
			r.heal()
		}
		from := r.now + 2
		served = append(served, r.until(servedIn, "a client is served, and "+broken, func() bool {
			return slices.ContainsFunc(r.clients, func(c *client) bool {
				return slices.ContainsFunc(c.callers, func(j *caller) bool { return j.last > from })
			})
		}))
		r.close()
	}
	t.Logf("%d rooms: the first client was served in %v", len(served), served)
}

// wroteTo reports whether a client has sent something to a node after that
// request, and after the questions of that tick.
func (c *client) wroteTo(id cluster.NodeID, last uint64, asked cluster.Tick) bool {
	r := c.host.router
	for reqID, ref := range r.pending {
		if ref.target == id && reqID > last {
			return true
		}
	}
	return r.health.groups[0].asked > asked
}

// TestServiceHealthDST_HealthyLeaderStays has a leader with nothing wrong. Its
// clients hear no node for a while, or end, or are idle, or their answers take
// long, and the clocks go at a pace of their own. The leader has to stay
// through all of it, and a client that hears the nodes again is served soon: a
// write that was lost just before that waits for twice RetransmitTicks, because
// by then the leader answers who leads.
//
// When the link of a client is back, its connections are not back at the same
// time: TCP sends again what was lost after a quarter of a second, and then
// after a wait that doubles each time. So here each one on which something was
// lost takes up to that quarter, or up to as long as the loss was ago, and half
// of them take all of it. But each is back 6.3 seconds after the loss at the
// latest. With nodes up to 90 milliseconds away, there and back, Linux has sent
// it again by then, or the transport has opened another connection.
func TestServiceHealthDST_HealthyLeaderStays(t *testing.T) {
	const againIn = 1800 // milliseconds
	var again spread
	for seed := uint64(1); seed <= 4*reachSeeds(t, 25, 4); seed++ {
		r := openRoom(t, seed, plan{size: []int{2, 3, 5}[seed%3], paces: seed%2 == 0})
		rng := testRNG(seed + 51_000)
		by := cluster.Tick(rng.Uint64N(451))
		for k := range 1 + rng.IntN(4) {
			c := r.client()
			c.late = func(_ cluster.NodeID, resp ClientResponse) cluster.Tick {
				if resp.Status == StatusOK {
					return by
				}
				return 0
			}
			c.writes(uint64(k+1), []cluster.Tick{20, 100, 900, 5000}[rng.IntN(4)])
			c.searches([]cluster.Tick{20, 100, 900, 5000}[rng.IntN(4)])
		}
		stays := func(millis int) {
			for range millis {
				if r.pass(1); !r.leads() {
					t.Fatalf("seed %d, at %d ms: a healthy leader left, for %v", seed, r.now, r.hosts[r.lead].Consensus().Lost)
				}
			}
		}
		for range 10 {
			stays(rng.IntN(3000))
			c := r.clients[rng.IntN(len(r.clients))]
			if c.callers[0].op == 0 || rng.IntN(3) == 0 {
				for _, j := range c.callers { // it is idle from now on, or not any more
					j.off = !j.off
				}
				continue
			}
			both, down := rng.IntN(2) == 0, 200+rng.IntN(5000) // its own link is down, one way or both
			for _, id := range r.nodes {
				r.net.DropsByEdge(id, c.id)
				if both {
					r.net.DropsByEdge(c.id, id)
				}
			}
			last, asked := c.host.router.reqSeq, c.host.router.health.groups[0].asked
			lost := map[cluster.NodeID]int{} // how long ago something was lost first
			for ms := range down {
				for _, id := range r.nodes {
					if lost[id] == 0 && c.wroteTo(id, last, asked) {
						lost[id] = down - ms
					}
				}
				stays(1)
			}
			back := map[way]int{} // in how many milliseconds each connection is
			for _, id := range r.nodes {
				most := 0
				if ago := lost[id]; ago > 0 {
					most = min(max(ago, 250), 6300-ago)
				}
				for _, w := range []way{{id, c.id}, {c.id, id}} {
					if back[w] = most; rng.IntN(2) == 0 {
						back[w] = rng.IntN(most + 1)
					}
				}
			}
			for ms := 0; len(back) > 0; ms++ {
				for w, in := range back {
					if in == ms {
						r.net.RestoreEdge(w.from, w.to)
						delete(back, w)
					}
				}
				stays(1)
			}
			w, from := c.callers[0], r.now
			if w.op != 0 && !w.off {
				again = append(again, r.until(againIn, "the client is served when it hears the nodes again", func() bool { return w.last > from }))
			}
		}
		stays(2000)
		r.close()
	}
	t.Logf("%d times a client heard no node and then all of them: it was served in %v", len(again), again)
}

// TestServiceHealthDST_TheLinkOfAClientComesAndGoes has a leader with nothing
// wrong and a client whose link goes down and comes back several times in a few
// seconds, over connections like the ones of TCP. The one with the leader can
// miss every moment in which the link was back, and be the last one that works
// again. The leader has to stay, and the client is served as soon as that
// connection works. Each time the link is down for longer than a round of
// questions, so the client sees it.
func TestServiceHealthDST_TheLinkOfAClientComesAndGoes(t *testing.T) {
	var again spread
	run := func(name string, seed uint64, pause cluster.Tick, times []int) {
		r := openRoom(t, seed, plan{size: []int{2, 3, 5}[seed%3], paces: seed%2 == 0, more: int(seed*37) % timeoutMillis, tcp: true}) //nolint:gosec // milliseconds of the test
		c := r.client()
		w := c.writes(1, pause)
		r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
		r.pass(1 + int(seed*53)%(1+int(pause))) //nolint:gosec // milliseconds of the test
		began := r.now
		stays := func(millis int) {
			for range millis {
				if r.pass(1); !r.leads() {
					t.Fatalf("%s, seed %d, %d ms after the link went down first: a healthy leader left, for %v", name, seed, r.now-began, r.hosts[r.lead].Consensus().Lost)
				}
			}
		}
		for i, millis := range times {
			for _, id := range r.nodes {
				c.link(id, i%2 == 0, i%2 == 0)
			}
			stays(millis)
		}
		for _, id := range r.nodes {
			c.link(id, false, false)
		}
		back := r.now
		for w.last <= back {
			if stays(1); r.now > back+(back-began)+6000 {
				t.Fatalf("%s, seed %d: %d ms after the link is back the client is not served", name, seed, r.now-back)
			}
		}
		again = append(again, int(w.last-back)) //nolint:gosec // milliseconds of the test
		stays(3000)
		r.close()
	}
	seeds := min(reachSeeds(t, 20, 2), 100)
	for seed := uint64(1); seed <= seeds; seed++ {
		for _, first := range []int{400, 800, 1600} {
			for _, back := range []int{50, 100, 200, 400} {
				for _, second := range []int{200, 400, 800} {
					run(fmt.Sprintf("down for %d ms, back for %d, and down for %d", first, back, second), seed, []cluster.Tick{1, 100, 700}[seed%3], []int{first, back, second})
				}
			}
		}
	}
	for seed := uint64(1); seed <= 20*seeds; seed++ {
		rng := testRNG(seed + 71_000)
		times := make([]int, 1+2*rng.IntN(10)) // down, back, down, and so on
		for i := range times {
			times[i] = []int{125, 1}[i%2] + rng.IntN(1500)
		}
		run(fmt.Sprintf("down and back for %v ms", times), seed, []cluster.Tick{1, 100, 1000, 3000}[rng.IntN(4)], times)
	}
	t.Logf("%d times the link of a client came and went: it was served in %v after it was back", len(again), again)
}

// TestServiceHealthDST_TheLinkFailsInARest has a leader with nothing wrong, and
// a client that does nothing for a while after its operations. A question to
// the leader is lost in a moment in which the link is down, and the operations
// end. Then the link is down for longer, while the client rests and sees
// nothing of that. The question can need as long again when it is back, and the
// leader has to stay.
func TestServiceHealthDST_TheLinkFailsInARest(t *testing.T) {
	rooms := 0
	for seed := uint64(1); seed <= min(reachSeeds(t, 40, 12), 400); seed++ {
		for _, down := range []int{300, 700, 1000, 1500, 2000, 3000} {
			// A node takes 300 ms for a request, so the second write waits for the
			// first.
			r := openRoom(t, seed, plan{size: []int{2, 3, 5}[seed%3], more: int(seed*37) % timeoutMillis, tcp: true, takes: 300})
			c := r.client()
			a, b := c.writes(1, 1), c.writes(2, 1)
			rest := func(is bool) { a.off, b.off = is, is }
			cut := func(is bool, millis int) {
				for _, id := range r.nodes {
					c.link(id, is, is)
				}
				r.pass(millis)
			}
			rest(true)
			r.pass(500)
			rest(false)
			r.until(1000, "the two begin", func() bool { return a.op != 0 && b.op != 0 })
			rest(true)
			r.pass(235)
			cut(true, 30)
			cut(false, 0)
			r.until(3000, "the two end", func() bool { return a.op == 0 && b.op == 0 })
			cut(true, down)
			cut(false, 5)
			a.off = false
			for range 7000 {
				if r.pass(1); !r.leads() {
					t.Fatalf("seed %d, a group of %d, and the link down for %d ms while the client rested: a healthy leader left, for %v", seed, len(r.nodes), down, r.hosts[r.lead].Consensus().Lost)
				}
			}
			r.close()
			rooms++
		}
	}
	t.Logf("%d times the link was down while the client rested, and the leader stayed", rooms)
}

// TestServiceHealthDST_TheFirstPacketIsLost has a leader with nothing wrong,
// and a client that has no connection with it, because it begins or has rested
// for half a minute. Its link is down for a moment when the first write goes
// out, so that one goes out again after a second. The questions to the others
// go out when the link is back, and they answer at once. The leader has to
// stay.
func TestServiceHealthDST_TheFirstPacketIsLost(t *testing.T) {
	var served spread
	for seed := uint64(1); seed <= min(reachSeeds(t, 20, 4), 200); seed++ {
		for _, size := range []int{2, 3, 5} {
			for _, down := range []int{20, 60, 150, 230} {
				r := openRoom(t, seed, plan{size: size, paces: seed%2 == 0, more: int(seed*37) % timeoutMillis, tcp: true})
				c := r.client()
				w := c.writes(1, 100)
				if rests := seed%4 == 0 && down == 150; rests {
					r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
					w.off = true
					r.pass(31_000)
					w.off = false
				}
				began := r.now
				for _, id := range r.nodes {
					c.link(id, true, true)
				}
				r.pass(down)
				for _, id := range r.nodes {
					c.link(id, false, false)
				}
				first := cluster.Tick(0) // when it is served
				for range 4000 {
					if r.pass(1); !r.leads() {
						t.Fatalf("seed %d, a group of %d, and the link down for the first %d ms: a healthy leader left after %d, for %v", seed, size, down, r.now-began, r.hosts[r.lead].Consensus().Lost)
					}
					if first == 0 && w.last > began {
						first = w.last
					}
				}
				if first == 0 {
					t.Fatalf("seed %d, a group of %d, and the link down for the first %d ms: the client is not served", seed, size, down)
				}
				served = append(served, int(first-began))
				r.close()
			}
		}
	}
	t.Logf("%d clients with no connection, and the first packet lost: served in %v", len(served), served)
}

// TestServiceHealthDST_RestsAfterASilence has a client that does nothing for a
// while after each operation, and waits for half a second for each, or for as
// long as it takes. Its link is down for some seconds, and when it is back the
// leader is the only node that the client does not hear. With half a second,
// each operation ends before the leader has had its time to come back. So the
// client has to go on asking after it, until the leader leaves.
func TestServiceHealthDST_RestsAfterASilence(t *testing.T) {
	for _, tc := range []struct{ waits, pause cluster.Tick }{
		{0, 1}, {0, 50}, {0, 150}, {0, 1000}, {0, 6000}, {500, 1}, {500, 150}, {500, 1000}, {500, 6000}, {500, 10_000},
	} {
		var served spread
		for seed := uint64(1); seed <= min(reachSeeds(t, 6, 1), 100); seed++ {
			for _, size := range []int{2, 3, 5} {
				for _, silence := range []int{1000, 3000, 5000, 11_000} {
					r := openRoom(t, seed, plan{size: size, more: int(seed*37) % timeoutMillis, tcp: true})
					c := r.client()
					w := c.writes(1, tc.pause)
					r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
					w.waits = tc.waits
					for _, id := range r.nodes {
						c.link(id, true, true)
					}
					r.pass(silence)
					for _, id := range r.nodes {
						c.link(id, id == r.lead, false)
					}
					back := r.now
					served = append(served, r.until(40_000, fmt.Sprintf("the client is served, in a group of %d, after a silence of %d ms, with a pause of %d, and waits for %d", size, silence, tc.pause, tc.waits), func() bool { return w.last > back }))
					r.close()
				}
			}
		}
		t.Logf("a pause of %d ms, and %d ms for each operation: %d clients were served in %v", tc.pause, tc.waits, len(served), served)
	}
}

// TestServiceHealthDST_OneCutWhileWritesWait has a leader with nothing wrong
// that takes some time for each write, so there are always many on their way,
// and a client whose link goes down once. It is back just after TCP tried again
// in vain what the client had sent to the leader. So the first thing that comes
// can be the answer to a write of before, over the other connection, while what
// the client sends has to wait for as long again. The leader has to stay.
func TestServiceHealthDST_OneCutWhileWritesWait(t *testing.T) {
	const callers, after = 20, 6000
	cuts, first := 0, 0
	for seed := uint64(1); seed <= min(reachSeeds(t, 20, 2), 200); seed++ {
		for _, takes := range []cluster.Tick{20, 40} { // milliseconds, and each write waits for the others
			for _, again := range []cluster.Tick{800, 1600, 3200} { // what TCP waits for after that
				r := openRoom(t, seed, plan{size: 3, more: int(seed*37) % timeoutMillis, tcp: true, takes: takes})
				c, rng := r.client(), testRNG(seed<<13+uint64(again)+uint64(takes))
				for n := range callers {
					c.writes(uint64(n)+1, cluster.Tick(1+rng.IntN(100))) //nolint:gosec // milliseconds of the test
				}
				r.pass(1500 + rng.IntN(1000))
				began := r.now
				for _, id := range r.nodes {
					c.link(id, true, true)
				}
				there, back := c.ways[way{c.id, r.lead}], c.ways[way{r.lead, c.id}]
				r.until(6000, "TCP tries again in vain", func() bool { return len(there.held) > 0 && there.wait == again })
				for _, id := range r.nodes {
					c.link(id, false, false)
				}
				if back.next < there.next {
					first++
				}
				down := r.now - began
				for range after {
					if r.pass(1); !r.leads() {
						t.Fatalf("seed %d, writes that wait for some %d ms, a cut of %d: a healthy leader left, for %v", seed, callers*takes, down, r.hosts[r.lead].Consensus().Lost)
					}
				}
				r.close()
				cuts++
			}
		}
	}
	t.Logf("%d cuts, and in %d of them the answers came back first: the leader stayed", cuts, first)
	if first < cuts/2 {
		t.Errorf("the answers came back first in %d of %d cuts, want half of them", first, cuts)
	}
}

// TestServiceHealthDST_AMuteLeaderAndABadLink has a leader that its client does
// not hear, and a client whose own link goes down for a moment now and then.
// After each of them every node has some time to come back. The leader has to
// leave all the same, and the client has to be served.
func TestServiceHealthDST_AMuteLeaderAndABadLink(t *testing.T) {
	const servedIn = 30_000                       // milliseconds
	for _, every := range []float64{1000, 3000} { // milliseconds between two of them, in the mean
		var served spread
		for seed := uint64(1); seed <= min(reachSeeds(t, 40, 6), 400); seed++ {
			for _, size := range []int{2, 3} {
				rng := testRNG(seed + 93_000)
				r := openRoom(t, seed, plan{size: size, paces: seed%2 == 0, more: int(seed*37) % timeoutMillis, tcp: true})
				c := r.client()
				w := c.writes(1, 100)
				r.until(1000, "a healthy group serves", func() bool { return w.first != 0 })
				began, down := r.now, false
				for w.last <= began && r.now < began+servedIn {
					for _, id := range r.nodes {
						c.link(id, down || id == r.lead, down)
					}
					millis := 1 + int(every*rng.ExpFloat64())
					if down {
						millis = 100 + rng.IntN(300)
					}
					for ; millis > 0 && w.last <= began; millis-- {
						r.pass(1)
					}
					down = !down
				}
				if w.last <= began {
					t.Errorf("seed %d, a group of %d, a link that goes down every %.0f ms: the client was not served in %d ms, and the leader that it does not hear leads: %t", seed, size, every, servedIn, r.leads())
				}
				served = append(served, int(w.last-began)) //nolint:gosec // milliseconds of the test
				r.close()
			}
		}
		t.Logf("the link goes down about every %.0f ms: %d clients were served in %v", every, len(served), served)
	}
}

// TestServiceHealthDST_SlowLeaderIsNotMute has a leader whose answers to a
// write take long, as when the disks of the others are slow, while it answers a
// search at once. It has to stay, and every write is served. One that is
// answered in less than twice RetransmitTicks is sent only once.
func TestServiceHealthDST_SlowLeaderIsNotMute(t *testing.T) {
	const writes = 5
	for _, tc := range []struct {
		name     string
		takes    []int // the milliseconds of each answer to a write, in turns
		everyone bool  // whether every answer of every node takes them
		once     bool
	}{
		{"all of them take 300 ms", []int{300}, false, true},
		{"all of them take 600 ms", []int{600}, false, true},
		{"all of them take 950 ms", []int{950}, false, true},
		{"all of them take 1500 ms", []int{1500}, false, false},
		{"all of them take 1900 ms", []int{1900}, false, false},
		{"one of three takes 1500 ms", []int{5, 5, 1500}, false, false},
		{"everything that a node says takes 600 ms", []int{600}, true, false},
	} {
		for _, busy := range []bool{false, true} {
			var took spread
			for seed := uint64(1); seed <= reachSeeds(t, 10, 2); seed++ {
				r := openRoom(t, seed, plan{more: int(seed*37) % timeoutMillis})
				c := r.client()
				w := c.writes(1, 10)
				c.late = func(_ cluster.NodeID, resp ClientResponse) cluster.Tick {
					if tc.everyone || resp.Status == StatusOK && resp.Index > 0 {
						return cluster.Tick(tc.takes[w.times%len(tc.takes)]) //nolint:gosec // it is one of the ones above
					}
					return 0
				}
				if busy {
					c.searches(100)
				}
				r.until(6000, tc.name+", and a write is served", func() bool { return w.first != 0 })
				before := r.hosts[r.lead].node.LastIndex()
				for range writes {
					last := w.times
					took = append(took, r.until(6000, tc.name+", and a write is served", func() bool { return w.times > last }))
				}
				if sent := r.hosts[r.lead].node.LastIndex() - before; tc.once && sent != writes {
					t.Fatalf("%s, seed %d: %d writes are %d entries of the log", tc.name, seed, writes, sent)
				}
				if !r.leads() {
					t.Fatalf("%s, seed %d: the leader left, for %v", tc.name, seed, r.hosts[r.lead].Consensus().Lost)
				}
				r.close()
			}
			t.Logf("%s, with searches: %t; a write was served in %v", tc.name, busy, took)
		}
	}
}

// TestServiceHealthDST_BusyLeader has nodes that take four milliseconds for
// each request, as with a slow disk, and so many callers that each of them has
// to wait for much longer than RetransmitTicks: all of them in one client, or
// each in a client of its own, half of them writing and half of them searching.
// At first they send again what the leader has not got to, because they do not
// know better, and can even take it for a mute one. Then they do, the leader
// stays, and nearly all that it does serves somebody, also after a moment in
// which it did nothing.
func TestServiceHealthDST_BusyLeader(t *testing.T) {
	const takes, learns, goesOn = 4, 10_000, 5000 // milliseconds
	for _, tc := range []struct {
		name             string
		clients, callers int
		off              bool
	}{
		{"a client with 600 callers", 1, 600, false},
		{"a client with 600 callers, without the signal", 1, 600, true},
		{"300 clients", 300, 1, false},
		{"300 clients, without the signal", 300, 1, true},
	} {
		var shares spread
		for seed := uint64(1); seed <= min(reachSeeds(t, 3, 1), 10); seed++ {
			r := openRoom(t, seed, plan{takes: takes, noClient: tc.off, noNodes: tc.off})
			for n := range tc.clients {
				c := r.client()
				for i := range tc.callers {
					if 2*i+n%2 < tc.callers {
						c.writes(1, 0)
					} else {
						c.searches(0)
					}
				}
			}
			r.pass(learns)
			lead := r.leader(0)
			term := r.hosts[lead].Consensus().Term
			for _, rests := range []int{0, 700} {
				for _, c := range r.clients {
					for _, j := range c.callers {
						j.times = 0
					}
				}
				r.inboxes[lead].next = r.now + cluster.Tick(rests) //nolint:gosec // milliseconds of the test
				r.pass(goesOn)
				served := 0
				for _, c := range r.clients {
					for _, j := range c.callers {
						served += j.times
					}
				}
				share := 100 * served * takes / (goesOn - rests)
				if shares = append(shares, share); share < 90 {
					t.Errorf("%s, seed %d, after a rest of %d ms: %d were served in %d ms, which is %d of 100 that could be", tc.name, seed, rests, served, goesOn, share)
				}
			}
			if st := r.hosts[lead].Consensus(); st.Role != raft.RoleLeader || st.Term != term {
				t.Errorf("%s, seed %d: a leader that is only busy left, for %v", tc.name, seed, st.Lost)
			}
			r.close()
		}
		slices.Sort(shares)
		t.Logf("%s: of 100 requests that the leader had time for, it served %d in half of the rooms, and %d at least", tc.name, shares[len(shares)/2], shares[0])
	}
}

// TestServiceHealthDST_MoreThanANodeCanDo has clients with one caller each,
// which rests for five seconds after each write, and a few more of them than
// one node can serve. So each write waits for more than a second, and no client
// hears the leader in that time. Once they have been served, they know how long
// that takes, also when another node leads. After two minutes the leader stays,
// and does as much as it can.
func TestServiceHealthDST_MoreThanANodeCanDo(t *testing.T) {
	const takes, settles, measured = 50, 120_000, 60_000 // milliseconds
	for _, clients := range []int{120, 140} {
		for seed := uint64(1); seed <= min(reachSeeds(t, 5, 1), 100); seed++ {
			r := openRoom(t, seed, plan{takes: takes, more: int(seed*37) % timeoutMillis})
			var all []*caller
			for range clients {
				j := r.client().writes(1, 5000)
				j.next = r.now + cluster.Tick(r.rng.IntN(5000)) //nolint:gosec // milliseconds of the test
				all = append(all, j)
			}
			r.pass(settles)
			for _, j := range all {
				j.times = 0
			}
			lead, left := r.leader(0), 0
			for range measured {
				r.pass(1)
				if now := r.leader(0); now != lead && now != cluster.None {
					lead, left = now, left+1
				}
			}
			served := 0
			for _, j := range all {
				served += j.times
			}
			if can := measured / takes; left > 0 || served < can*95/100 {
				t.Errorf("seed %d, %d clients: in a minute %d writes were served, of the %d that a node can, and the leader changed %d times", seed, clients, served, can, left)
			}
			r.close()
		}
	}
}

// TestServiceHealthDST_StoppedLeader has a leader that stops, after answers
// that were quick or slow, with one caller or twenty that wait for it. The
// clients ask for the next leader before their attempts are due, so all of them
// are served as soon as there is one.
func TestServiceHealthDST_StoppedLeader(t *testing.T) {
	const servedIn = 1000 // milliseconds
	for _, late := range []cluster.Tick{0, 1000} {
		for _, callers := range []int{1, 20} {
			var served spread
			for seed := uint64(1); seed <= reachSeeds(t, 20, 3); seed++ {
				r := openRoom(t, seed, plan{size: []int{3, 5}[seed%2]})
				c := r.client()
				c.late = func(from cluster.NodeID, resp ClientResponse) cluster.Tick {
					if from == r.lead && resp.Status == StatusOK {
						return late
					}
					return 0
				}
				for k := range callers {
					c.writes(uint64(k+1), 50)
				}
				r.pass(1000 + int(late)*2 + r.rng.IntN(1000)) //nolint:gosec // it is one of the two above
				r.stop(r.lead)
				c.onWay = nil // it is lost too
				at := r.now
				served = append(served, r.until(servedIn, "every caller is served by another node", func() bool {
					return !slices.ContainsFunc(c.callers, func(j *caller) bool { return j.last <= at })
				}))
				r.close()
			}
			t.Logf("answers of %d ms, %d callers: all of them served in %v", late, callers, served)
		}
	}
}

// TestServiceHealthDST_OneFaultAtATime has each leader but one stop for three
// seconds, ten seconds apart, and then it cuts the next one off from its peers.
// The client has found each of them silent before, and has to go on past the
// last one.
func TestServiceHealthDST_OneFaultAtATime(t *testing.T) {
	const servedIn = 1000 // milliseconds
	var served spread
	for seed := uint64(1); seed <= reachSeeds(t, 20, 3); seed++ {
		r := openRoom(t, seed, plan{size: []int{3, 5}[seed%2]})
		w := r.client().writes(1, 100)
		r.pass(1000)
		for range r.nodes[1:] {
			r.stop(r.leader(0))
			r.pass(3000)
			r.heal()
			r.pass(10_000)
		}
		r.cutOff(r.leader(0), true, true)
		r.pass(300) // what it had begun, until it steps down
		at := r.now
		served = append(served, r.until(servedIn, "the client is served by the majority", func() bool { return w.last > at }))
		r.close()
	}
	t.Logf("%d clients: served in %v", len(served), served)
}

// TestServiceHealthDST_MuteLeadersOfTwoShards has the leader of one shard mute,
// or of the other, or of both. The client writes to both and searches them, and
// all of it has to be served.
func TestServiceHealthDST_MuteLeadersOfTwoShards(t *testing.T) {
	const servedIn = 2100 // milliseconds
	for _, muted := range [][]int{{0}, {1}, {0, 1}} {
		var served spread
		for seed := uint64(1); seed <= reachSeeds(t, 10, 2); seed++ {
			r := openRoom(t, seed, plan{shards: 2, more: int(seed*37) % timeoutMillis})
			c := r.client()
			for _, shard := range muted {
				r.net.DropsByEdge(r.leader(shard), c.id)
			}
			shards := cluster.ShardMap{Groups: r.groups}
			for id, left := uint64(1), 2; left > 0; id++ {
				if shards.ShardFor(id) == left-1 {
					c.writes(id, 100_000)
					left--
				}
			}
			c.searches(100_000)
			served = append(served, r.until(servedIn, fmt.Sprintf("the leaders of %v are mute, and everything is served", muted), func() bool {
				return !slices.ContainsFunc(c.callers, func(j *caller) bool { return j.first == 0 })
			}))
			r.close()
		}
		t.Logf("the leaders of %v are mute: a write to each shard and a search were served in %v", muted, served)
	}
}

// TestServiceHealthDST_LoneWordAtEveryMoment has a healthy leader that no
// client asks, and a client that says to one of the others, once, that it does
// not hear the leader, and ends. The leader has to stay, also when the clocks
// do not go at one pace.
func TestServiceHealthDST_LoneWordAtEveryMoment(t *testing.T) {
	for seed := uint64(1); seed <= reachSeeds(t, 10, 5); seed++ {
		for begins := range timeoutMillis {
			r := openRoom(t, seed, plan{more: begins, paces: true})
			other := r.nodes[0]
			if other == r.lead {
				other = r.nodes[1]
			}
			frame, err := EncodeClientRequest(routerID, other, ClientRequest{Op: ReqLeader, ID: uint64(r.lead)})
			if err != nil {
				t.Fatalf("seed %d: encode: %v", seed, err)
			}
			if err := r.endpoint(routerID)(func(cluster.NodeID, []byte) {}).Send(other, frame); err != nil {
				t.Fatalf("seed %d: send: %v", seed, err)
			}
			if r.pass(10 * timeoutMillis); !r.leads() {
				t.Fatalf("seed %d, a client that says it to node %d at %d ms: the leader left, for %v", seed, other, begins, r.hosts[r.lead].Consensus().Lost)
			}
			r.close()
		}
	}
}
