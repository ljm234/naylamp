package naylamp

import (
	"sync"
	"testing"

	"naylamp/engine/cluster"
)

// This file shows, inside the deterministic simulation, what happens when a
// host sends while it holds its lock. Under a partition the leader makes a
// blocking Send toward the cut peer, the whole node stops, and the client hears
// nothing until its deadline although the cluster still has a quorum.
// lock_probe_test.go checks the lock itself. The tests here check what the
// client sees, for a write and for a linearizable search.
//
// The fabric cannot see the mutex of the host, so the trigger is in a transport
// of the test. When a Send is issued while the owner holds its mutex and the
// edge to the destination is cut, that transport freezes the sender on the
// fabric: its deliveries wait and the driver skips its tick, as with a thread
// stuck in a 30 second socket write. A host that sends outside its lock never
// triggers it, and the same schedule completes the write.
//
// The freeze lasts longer than the client waits. A real one is shorter, since a
// blocked write returns at the socket timeout, and it happens again at the next
// dial. The client has 120 rounds. The healthy path takes well under 30, and
// 120 covers two retransmissions of the router, which do not help a client
// aimed at a frozen node.
//
// The tests do not require Freezes to move, because with a correct
// host it never does. What shows that they are not empty is the
// traffic toward the cut edge.

// freezeOnUnderMuSendTransport is the active sibling of lockProbeTransport
// (which stays a pure observer so the seam pin keeps its exact counts). It
// adds the trigger: a Send under the owner's mutex toward a cut edge freezes
// the sender on the fabric for stall ticks. The cut edges are test-owned: the
// test itself calls Partition, so it hands the decorator the same set instead
// of asking the fabric. The mutex is late-bound after NewHost returns, for the
// same reason as in lock_probe_test.go.
type freezeOnUnderMuSendTransport struct {
	inner cluster.Transport
	net   *cluster.SimNet
	self  cluster.NodeID
	mu    *sync.Mutex // late-bound owner mutex; nil until the host exists
	stall cluster.Tick

	blockedTo map[cluster.NodeID]bool // cut edges out of self, armed by the test

	sendsTotal       int64
	underMuSends     int64
	blockedEdgeSends int64 // sends aimed at a cut edge, the non-vacuity witness
}

// Send probes the owner's mutex, arms the freeze when a locked send targets a
// cut edge, and always forwards so the fabric sees identical traffic.
func (p *freezeOnUnderMuSendTransport) Send(to cluster.NodeID, data []byte) error {
	p.sendsTotal++
	underMu := false
	if p.mu != nil {
		if p.mu.TryLock() {
			p.mu.Unlock()
		} else {
			underMu = true
			p.underMuSends++
		}
	}
	if p.blockedTo[to] {
		p.blockedEdgeSends++
		if underMu {
			// The blocking write: the sender's one thread is now stuck inside
			// its critical section. Freeze acts at delivery time and the
			// driver skips frozen ticks, so nothing this node owns makes
			// progress until the window ends.
			p.net.Freeze(p.self, p.stall)
		}
	}
	return p.inner.Send(to, data)
}

// Close releases the wrapped endpoint.
func (p *freezeOnUnderMuSendTransport) Close() error { return p.inner.Close() }

// blockedSenderOutcome is one scenario run's observable result, compared
// across the double replay. The neighbor fields stay zero for the put flavor;
// the search flavor fills them from the completed result, so the replay pins
// the returned data and not just the status.
type blockedSenderOutcome struct {
	leader           cluster.NodeID
	done             bool
	status           ClientStatus
	exhausted        bool
	index            uint64
	neighborCount    int
	topNeighborID    uint64
	blockedEdgeSends int64
	underMuSends     int64
}

// blockedSenderOp selects which client operation the scenario pushes through
// the router once the partition is up and the trigger is armed. The put
// flavor is the original gate reproduction; the search flavor is its
// linearizable-read twin, added because the real gate stalled on Search and
// the system-level test only exercised a write.
type blockedSenderOp int

const (
	blockedSenderPut blockedSenderOp = iota
	blockedSenderSearch
)

// blockedSenderSeedID is the vector the search flavor seeds on the healthy
// path, so the Search under partition has a neighbor to return.
const blockedSenderSeedID uint64 = 7

// runBlockedSenderScenario drives one full scenario: elect a single-shard
// leader, cut the leader's edge toward one follower and arm the trigger on it,
// then push one client operation (a put or a search, per op) through the
// router and poll it for the client budget. The search flavor first seeds one
// vector on the healthy path, before the partition exists, so the data it
// queries is infrastructure and never part of the outcome under test; the put
// flavor skips the seeding and keeps its original schedule untouched.
// Infrastructure failures fatal immediately; the client outcome is returned
// for the caller to judge, so the replay can run twice.
func runBlockedSenderScenario(t *testing.T, op blockedSenderOp) blockedSenderOutcome {
	t.Helper()

	// seed is a runtime var so the per-node mix wraps mod 2^64, as in the
	// seeded sweep; a const would overflow at compile time.
	var seed uint64 = 0xB10C3

	// Latency jitters so deliveries reorder, but nothing drops or duplicates
	// at random: the freeze must be the only fault in the run.
	net := cluster.NewSimNet(seed, cluster.SimConfig{MinLatency: 1, MaxLatency: 4})

	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	shard := []cluster.NodeID{1, 2, 3}

	hosts := map[cluster.NodeID]*Host{}
	probes := map[cluster.NodeID]*freezeOnUnderMuSendTransport{}
	var rh *RouterHost
	defer func() {
		if rh != nil {
			_ = rh.Close()
		}
		for _, id := range shard {
			if h := hosts[id]; h != nil {
				_ = h.Close()
			}
		}
		net.Close()
	}()

	// stallTicks outlives the whole client budget on purpose: the real 30
	// second socket write outlives the real 20 second client deadline. See the
	// file comment for why this overestimates the bounded real outage.
	const stallTicks cluster.Tick = 5000

	nodeSeed := func(id cluster.NodeID) uint64 {
		return seed*0x9E3779B97F4A7C15 + uint64(id)*0x100000001B3
	}
	for _, id := range shard {
		node, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(nodeSeed(id)), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		probe := &freezeOnUnderMuSendTransport{
			net:       net,
			self:      id,
			stall:     stallTicks,
			blockedTo: map[cluster.NodeID]bool{},
		}
		hid := id
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			tr, terr := net.Endpoint(hid, h)
			if terr != nil {
				t.Fatalf("endpoint %d: %v", hid, terr)
			}
			probe.inner = tr
			return probe
		})
		if err != nil {
			t.Fatalf("host %d: %v", id, err)
		}
		probe.mu = &host.mu // late binding, as in lock_probe_test.go
		probes[id] = probe
		hosts[id] = host
	}

	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	rh, err = NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		tr, terr := net.Endpoint(routerID, h)
		if terr != nil {
			t.Fatalf("router endpoint: %v", terr)
		}
		return tr
	})
	if err != nil {
		t.Fatalf("router host: %v", err)
	}

	// advance is the SilentTarget round extended with the freeze contract: a
	// frozen node's tick is skipped, because its one thread is stuck inside
	// the blocking send. The fabric already defers its deliveries.
	advance := func() {
		for _, id := range shard {
			if net.Frozen(id) {
				continue
			}
			if terr := hosts[id].Tick(); terr != nil {
				t.Fatalf("host %d tick: %v", id, terr)
			}
		}
		net.Tick()
		if terr := rh.Tick(net.Clock().Now()); terr != nil {
			t.Fatalf("router host tick: %v", terr)
		}
	}
	drivePoll := func(opID uint64, budget int) (RouteResult, bool) {
		for i := 0; i < budget; i++ {
			advance()
			if res, ok := rh.Result(opID); ok {
				return res, true
			}
		}
		return RouteResult{}, false
	}

	const electBudget = 600
	leader := cluster.None
	for i := 0; i < electBudget; i++ {
		advance()
		if leader = hostLeaderOf(hosts, shard); leader != cluster.None {
			break
		}
	}
	if leader == cluster.None {
		t.Fatalf("shard did not elect a leader within %d rounds", electBudget)
	}

	// The search flavor needs data to return. It is seeded here, after the
	// election and before the partition, so the seeding Upsert completes on
	// the healthy path and cannot interact with the trigger.
	if op == blockedSenderSearch {
		seedOp, serr := rh.Upsert(blockedSenderSeedID, []float32{1, 0, 0})
		if serr != nil {
			t.Fatalf("seed upsert: %v", serr)
		}
		if res, ok := drivePoll(seedOp, 300); !ok || res.Status != StatusOK || res.Index == 0 {
			t.Fatalf("seed upsert did not complete on the healthy path: done=%v %+v", ok, res)
		}
	}

	// Cut the leader's outbound edge toward one follower and arm the trigger on
	// exactly that edge. Outbound only: the leader keeps hearing everyone and
	// keeps a healthy write quorum through the other follower.
	victim := cluster.None
	for _, id := range shard {
		if id != leader {
			victim = id
			break
		}
	}
	net.Partition(leader, victim)
	probes[leader].blockedTo[victim] = true

	// Three rounds cover at least one heartbeat interval, so the buggy leader
	// has sent into the cut edge under its lock and frozen before the client
	// op is issued. Against a fixed host these rounds are just quiet traffic.
	for i := 0; i < 3; i++ {
		advance()
	}

	// The client: exactly one operation, never re-issued. The budget spans two
	// router retransmit windows (2 x 50 ticks) plus the whole healthy
	// resolution path, so only a node that never answers can exhaust it.
	const clientBudget = 120
	var opID uint64
	switch op {
	case blockedSenderPut:
		opID, err = rh.Upsert(9, []float32{1, 0, 0})
	case blockedSenderSearch:
		opID, err = rh.Search([]float32{1, 0, 0}, 1)
	}
	if err != nil {
		t.Fatalf("router host client op: %v", err)
	}
	res, done := drivePoll(opID, clientBudget)

	out := blockedSenderOutcome{
		leader:           leader,
		done:             done,
		status:           res.Status,
		exhausted:        res.Exhausted,
		index:            res.Index,
		blockedEdgeSends: probes[leader].blockedEdgeSends,
		underMuSends:     probes[leader].underMuSends,
	}
	out.neighborCount = len(res.Neighbors)
	if out.neighborCount > 0 {
		out.topNeighborID = res.Neighbors[0].ID
	}
	return out
}

// TestClusterDST_BlockedSenderStarvesClient checks that, with one leader edge
// cut, a client write through the router still completes, because the leader
// holds quorum through the reachable follower and pre-vote keeps the cut
// follower from deposing it. A leader that blocks inside its lock freezes and
// answers no one, and the client runs out of a budget no healthy schedule comes
// near. The scenario runs twice on one seed, so that the outcome is known to be
// deterministic before it is judged.
func TestClusterDST_BlockedSenderStarvesClient(t *testing.T) {
	first := runBlockedSenderScenario(t, blockedSenderPut)
	second := runBlockedSenderScenario(t, blockedSenderPut)

	if first != second {
		t.Fatalf("replay diverged on one seed:\nfirst:  %+v\nsecond: %+v", first, second)
	}
	if first.blockedEdgeSends == 0 {
		t.Fatalf("no traffic toward the cut edge: the scenario never exercised the seam, outcome %+v", first)
	}
	if !first.done || first.status != StatusOK || first.exhausted || first.index == 0 {
		t.Fatalf("client Upsert did not complete under partition: done=%v status=%v exhausted=%v index=%d (leader %d, %d sends under its lock); the leader stalled doing network I/O under its lock and never answered, expected StatusOK",
			first.done, first.status, first.exhausted, first.index, first.leader, first.underMuSends)
	}
}

// TestClusterDST_BlockedSenderStarvesClientSearch is the same test for a
// search. A search waits for a read round that a stopped leader can never
// confirm, so it needs a case of its own. With a host that sends outside its
// lock the freeze never starts, and the search completes.
func TestClusterDST_BlockedSenderStarvesClientSearch(t *testing.T) {
	first := runBlockedSenderScenario(t, blockedSenderSearch)
	second := runBlockedSenderScenario(t, blockedSenderSearch)

	if first != second {
		t.Fatalf("replay diverged on one seed:\nfirst:  %+v\nsecond: %+v", first, second)
	}
	if first.blockedEdgeSends == 0 {
		t.Fatalf("no traffic toward the cut edge: the scenario never exercised the seam, outcome %+v", first)
	}
	if !first.done || first.status != StatusOK || first.exhausted {
		t.Fatalf("client Search did not complete under partition: done=%v status=%v exhausted=%v (leader %d, %d sends under its lock); a leader that stalls doing network I/O under its lock parks the read round forever, expected StatusOK",
			first.done, first.status, first.exhausted, first.leader, first.underMuSends)
	}
	if first.index != 0 {
		t.Fatalf("a search resolves with a zero index, got %d: this can only be a crossed write ack", first.index)
	}
	if first.neighborCount != 1 || first.topNeighborID != blockedSenderSeedID {
		t.Fatalf("search under partition returned the wrong data: %d neighbors, top id %d, want exactly vector %d seeded on the healthy path",
			first.neighborCount, first.topNeighborID, blockedSenderSeedID)
	}
}
