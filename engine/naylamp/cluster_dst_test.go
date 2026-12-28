package naylamp

import (
	"maps"
	"math"
	"os"
	"slices"
	"sort"
	"strconv"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/vector"
)

// clusterIDRange bounds the record ids the schedule writes: a small, closed
// range so both shards fill and every live set stays inside the well separated
// regime the oracle relies on.
const clusterIDRange = 12

// vecFor is the deterministic, injective vector for a record id: the same shape
// the scatter-gather oracle test uses. Distinct ids land at strictly increasing
// cosine distance from {1,0,0} with wide pairwise separation, so the brute-force
// order is unambiguous by construction (self-checked at quiesce) rather than by
// relaxing the value tolerance. Re-putting an id writes the same vector, so the
// oracle's "last value" for an id is always this vector and the oracle tracks a
// live set.
func vecFor(id uint64) []float32 {
	return []float32{1, float32(id) * 0.15, 0.2}
}

// clusterSeedOutcome is one seed's converged conclusion plus the schedule
// coverage it exercised. The sweep aggregates the counters for its gate and the
// replay test compares the conclusion.
type clusterSeedOutcome struct {
	shardHash  [2][32]byte
	oracleSize int
	elections  int
	// reelections counts the leader changes after the first one of each shard.
	// The setup needs a leader in both shards, so a count of all elections is
	// at least two in every run and shows nothing. A re-election happens only
	// when a fault deposed a leader.
	reelections  int
	partitions   int
	crashes      int
	acked        int
	readsChecked int
	together     int // writes that were acknowledged while another one was in flight
	restarted    int // clients that were started again with writes in flight
	installs     int // snapshots that a leader sent and a follower took
	skew         int // ticks between the fastest clock and the slowest one
	stats        cluster.SimStats
}

// runClusterSeed builds a two-shard, six-replica cluster over one seeded
// SimNet, runs a bounded schedule of client operations and faults against a
// RouterHost, waits until the cluster is quiet, and asserts that the replicas
// are equal and that what was acknowledged is there. It depends only on the
// seed, so the same seed replays the same history (see
// TestClusterDST_DeterministicReplay).
//
// Durability is checked from the outside, and the harness does not read the
// committed log of a node. Every operation the RouterHost acknowledged is
// present at the end with its last value, the number of records of each shard
// matches the oracle, and the replicas of a shard have the same hash. Reads are
// checked in the same way while faults are active: after the ack of a write or
// a delete, a search for that id has to reflect it, which is the visible effect
// of the ReadIndex barrier. The log and the read index themselves are checked
// in TestClusterDST_CommittedLogIsFaithful and
// TestClusterDST_ReadIndexLinearizableLiteral.
func runClusterSeed(t *testing.T, seed uint64) clusterSeedOutcome {
	t.Helper()

	// One deterministic model per seed. The fabric's fault profile is
	// derived from the seed within modest ranges. Latency jitters between 1 and
	// 6 ticks so deliveries reorder; drop and dup stay low, 2% to 5%, on
	// purpose: a consensus cluster only makes progress when most messages land,
	// and the point of this harness is to converge under chaos, not to model a
	// dead network. The raft safety sweep runs at 12% for a leaderless stress
	// test; this cluster carries client work end to end, so it sits lower.
	minLat := cluster.Tick(1 + (seed/16)%2)    // 1 or 2 ticks of floor latency
	maxLat := minLat + cluster.Tick(2+seed%3)  // minLat+2 .. minLat+4, at most 6
	dropProb := 0.02 + 0.01*float64(seed%4)    // 0.02 .. 0.05
	dupProb := 0.02 + 0.01*float64((seed/4)%4) // 0.02 .. 0.05
	net := cluster.NewSimNet(seed, cluster.SimConfig{
		MinLatency: minLat, MaxLatency: maxLat, DropProb: dropProb, DupProb: dupProb,
	})

	// Two shards of three replicas: ids 1,2,3 on shard 0 and 4,5,6 on shard 1.
	// Each node knows only its own group's membership; the shared fabric routes
	// every group's consensus traffic by node id.
	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 4}, {ID: 5}, {ID: 6}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}
	shardIDs := [][]cluster.NodeID{{1, 2, 3}, {4, 5, 6}}
	allIDs := []cluster.NodeID{1, 2, 3, 4, 5, 6}
	groupCfg := map[cluster.NodeID]cluster.Config{1: cfg0, 2: cfg0, 3: cfg0, 4: cfg1, 5: cfg1, 6: cfg1}

	dirs := map[cluster.NodeID]string{}
	for _, id := range allIDs {
		dirs[id] = t.TempDir() // saved per id so a restart recovers from the same store
	}
	// Two seeds of three compact the log, every two or every five entries, so a
	// follower that was away needs a snapshot of the leader.
	compactEvery := []uint64{0, 2, 5}[(seed/12)%3]
	restarts := map[cluster.NodeID]uint64{}
	hosts := map[cluster.NodeID]*Host{}
	var rh *RouterHost

	defer func() {
		if rh != nil {
			_ = rh.Close()
		}
		for _, id := range allIDs {
			if h := hosts[id]; h != nil {
				_ = h.Close()
			}
		}
		net.Close()
	}()

	// Node election timing draws from a generator seeded apart from both the
	// fabric (seeded with the raw seed) and the chaos schedule below, so the
	// three sources of randomness never alias. A restart re-seeds with the
	// restart count folded in, still a pure function of the seed.
	nodeSeed := func(id cluster.NodeID, gen uint64) uint64 {
		return seed*0x9E3779B97F4A7C15 + uint64(id)*0x100000001B3 + gen
	}
	open := func(id cluster.NodeID) {
		node, err := OpenNode(dirs[id], id, groupCfg[id], 3, testRNG(nodeSeed(id, restarts[id])), NodeOptions{ApplyLater: true, CompactEvery: compactEvery})
		if err != nil {
			t.Fatalf("seed %d: open %d: %v", seed, id, err)
		}
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			tr, terr := net.Endpoint(id, h)
			if terr != nil {
				t.Fatalf("seed %d: endpoint %d: %v", seed, id, terr)
			}
			return tr
		})
		if err != nil {
			t.Fatalf("seed %d: host %d: %v", seed, id, err)
		}
		hosts[id] = host
	}
	for _, id := range allIDs {
		open(id)
	}

	// The router speaks as its own identity (routerID, distinct from every
	// replica), wired as one more endpoint by the pattern of the failover test:
	// its handler feeds each inbound frame to the router and re-emits whatever it
	// produces by the To in the envelope (RouterHost.deliver does exactly this).
	// Under SimNet the fabric routes by endpoint id, so AddPeer does not apply
	// and a restarted node is reachable again the instant it re-registers.
	//
	// The client can be started again with operations in flight. The answers to the
	// one before reach the new one, because it has the same id, so each begins its
	// request ids at a number of its own, as the commands do.
	clients := testRNG(seed ^ 0xC11E47C11E47C11E)
	openRouter := func() {
		router, err := NewRouterWithOptions(routerID, sm, RouterOptions{FirstRequest: clients.Uint64()>>1 + 1})
		if err != nil {
			t.Fatalf("seed %d: new router: %v", seed, err)
		}
		rh, err = NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
			tr, terr := net.Endpoint(routerID, h)
			if terr != nil {
				t.Fatalf("seed %d: router endpoint: %v", seed, terr)
			}
			return tr
		})
		if err != nil {
			t.Fatalf("seed %d: router host: %v", seed, err)
		}
	}
	openRouter()

	// Schedule counters, read back for the coverage gate and the replay.
	var elections, reelections, partitions, crashes, acked, readsChecked, together, installs, clientRestarts int
	lastLeader := [2]cluster.NodeID{cluster.None, cluster.None}
	// seated[sh] records that shard sh has already had one leader, so the next
	// change is a re-election rather than the initial seating the init loop
	// forces. See clusterSeedOutcome.reelections for why the distinction is the
	// whole difference between a gate that can fail and one that cannot.
	var seated [2]bool

	trackElections := func() {
		for sh := range shardIDs {
			cur := hostLeaderOf(hosts, shardIDs[sh])
			if cur != lastLeader[sh] {
				if cur != cluster.None {
					elections++
					if seated[sh] {
						reelections++
					}
					seated[sh] = true
				}
				lastLeader[sh] = cur
			}
		}
	}
	// apply does up to limit pieces of the work a host has left, or all of it
	// when limit is negative.
	apply := func(id cluster.NodeID, limit int) {
		h, up := hosts[id]
		for more := up; more && limit != 0; limit-- {
			var aerr error
			if more, aerr = h.Apply(); aerr != nil {
				t.Fatalf("seed %d: host %d apply: %v", seed, id, aerr)
			}
		}
	}
	// lag draws how much each host applies in a round, from a stream of its own.
	// The state of a replica falls behind what the group committed, as it does in
	// a process that applies in another goroutine, so a read that did not wait
	// for the applied state would miss a write.
	lag := testRNG(seed ^ 0x0FF5E70FF5E70FF5)
	// The clocks of the nodes do not run at the same speed. pace is how many ticks
	// each one gives in a hundred rounds, from a stream of its own, and owed is what
	// is left of that. ticks counts them.
	paces := testRNG(seed ^ 0xC10C4C10C4C10C4C)
	pace, owed, ticks := map[cluster.NodeID]int{}, map[cluster.NodeID]int{}, map[cluster.NodeID]int{}
	for _, id := range allIDs {
		pace[id] = 80 + paces.IntN(46)
	}
	// advance is one deterministic round: tick every present host in id order,
	// as many times as its clock says, let each apply a little, then tick the
	// fabric, then note any leadership change. No wall clock.
	advance := func() {
		for _, id := range allIDs {
			for owed[id] += pace[id]; owed[id] >= 100; owed[id] -= 100 {
				tickHosts(t, hosts, []cluster.NodeID{id})
				ticks[id]++
			}
		}
		for _, id := range allIDs {
			apply(id, lag.IntN(3))
		}
		net.Tick()
		trackElections()
	}
	// drivePoll waits a bounded number of ticks for one operation. This harness
	// does not tick the RouterHost, so nothing is sent again, and an operation
	// that does not resolve in that time is never acknowledged.
	drivePoll := func(opID uint64, budget int) (RouteResult, bool) {
		for range budget {
			advance()
			if res, ok := rh.Result(opID); ok {
				return res, true
			}
		}
		return RouteResult{}, false
	}

	// Fault state: at most one partition episode and one crashed node live at a
	// time, mirroring the single-slot chaos of the raft safety sweep so a shard
	// keeps its quorum often enough to make progress.
	partitioned := false
	var blockedEdges [][2]cluster.NodeID
	partNode := cluster.None
	downNode := cluster.None

	shardOfNode := func(v cluster.NodeID) int {
		for sh := range shardIDs {
			if slices.Contains(shardIDs[sh], v) {
				return sh
			}
		}
		return 0
	}
	// shardImpaired reports whether the current fault episode robs a shard of a
	// replica, so it may lack quorum. Writes go only to an unimpaired shard: see
	// runOp for why an at-most-once client protocol forces that.
	shardImpaired := func(s int) bool {
		if downNode != cluster.None && shardOfNode(downNode) == s {
			return true
		}
		return partitioned && shardOfNode(partNode) == s
	}
	crashNode := func(v cluster.NodeID) {
		installs += hosts[v].node.installs
		_ = hosts[v].Close() // Close detaches the endpoint: a crashed node
		delete(hosts, v)     // vanishes from the fabric and stops ticking
		downNode = v
		crashes++
	}
	restartNode := func(v cluster.NodeID) {
		restarts[v]++
		open(v) // recovery is real: OpenNode replays the committed log from dirs[v]
		downNode = cluster.None
	}

	// The chaos generator is separate from the node and fabric streams.
	chaos := testRNG(seed ^ 0xC0FFEE5CA1AB1E)
	// readGen decides when to fire a read-your-writes probe. It is a fourth
	// stream, seeded apart from the node, fabric and chaos generators so it never
	// aliases them: turning the checker on draws from readGen alone and leaves the
	// chaos schedule's fault decisions for a seed exactly as they were, so a seed
	// exercises the same fault history with the probe on or off.
	readGen := testRNG(seed ^ 0x5EAD5EAD5EAD5EAD)
	// others draws how many more writes go out together with one, and to which
	// ids, from a stream of its own for the same reason.
	others := testRNG(seed ^ 0x07E425707E425707)

	// First bring both shards to an initial leader, then run the bounded
	// chaos loop. Each round advances once, then with the higher probability
	// runs one client op, then with the lower probability injects one fault.
	const initBudget = 600
	elected := false
	for range initBudget {
		advance()
		if hostLeaderOf(hosts, shardIDs[0]) != cluster.None && hostLeaderOf(hosts, shardIDs[1]) != cluster.None {
			elected = true
			break
		}
	}
	if !elected {
		t.Fatalf("seed %d: shards did not both elect an initial leader within %d rounds", seed, initBudget)
	}

	oracle := map[uint64][]float32{}
	const opBudget = 30
	const searchBudget = 18
	const opReissues = 10
	// readCheckBudget bounds the ticks a read has to complete, and
	// readCheckProb is how often the schedule fires one right after the
	// ack of a write or a delete. A read that does not complete inside
	// the budget asserts nothing, so the budget only has to be enough
	// for a healthy cluster.
	const readCheckBudget = 60
	const readCheckProb = 0.5

	// write is one write of the client. A new attempt sends it again.
	type write struct {
		id   uint64
		send func() (uint64, error)
	}

	// checkAll is the first thing that a client does after it was started again:
	// it asks for every vector there is. If it took an answer to the client before
	// it for its own, some would be missing. The ids being written can be there or
	// not, and all the others have to be as the oracle says. Like the reads
	// below, a search that does not complete asserts nothing.
	checkAll := func(writing []write) {
		opID, err := rh.Search([]float32{1, 0, 0}, clusterIDRange)
		if err != nil {
			t.Fatalf("seed %d: search of the new client: %v", seed, err)
		}
		res, done := drivePoll(opID, readCheckBudget)
		if !done || res.Status != StatusOK || res.Exhausted {
			return
		}
		sure := func(id uint64) bool {
			return !slices.ContainsFunc(writing, func(w write) bool { return w.id == id })
		}
		var got, want []uint64
		for _, nb := range res.Neighbors {
			if sure(nb.ID) {
				got = append(got, nb.ID)
			}
		}
		for id := range oracle {
			if sure(id) {
				want = append(want, id)
			}
		}
		slices.Sort(got)
		slices.Sort(want)
		if !slices.Equal(got, want) {
			t.Fatalf("seed %d: the new client finds the ids %v, want %v", seed, got, want)
		}
		readsChecked++
	}

	// reissueUntilOK drives a write to an OK, with a new operation for each
	// attempt. That is what a caller of the RouterHost is expected to do,
	// since nothing is sent again here. It is called only when the target
	// shard has no fault, and faults do not change during the call, so the
	// shard keeps its full quorum and the write commits. A new attempt only
	// makes up for a lost request or a lost ack. It returns true once the
	// write is known to be committed. With several writes, all of them are in
	// flight at once, and it returns true when that holds for every one.
	reissueUntilOK := func(writes ...write) bool {
		pending := writes
		for attempt := 0; attempt < opReissues && len(pending) > 0; attempt++ {
			ops := make([]uint64, len(pending))
			for i := range pending {
				opID, err := pending[i].send()
				if err != nil {
					t.Fatalf("seed %d: router op: %v", seed, err)
				}
				ops[i] = opID
			}
			acks := make([]bool, len(pending))
			waiting := len(pending)
			// One attempt in eight does not live to its answers: the client is
			// started again a few ticks after it sent the writes.
			dies := opBudget
			if clients.IntN(8) == 0 {
				dies = 1 + clients.IntN(8)
			}
			for i := 0; i < opBudget && waiting > 0; i++ {
				advance()
				for j, opID := range ops {
					if res, done := rh.Result(opID); done {
						waiting--
						acks[j] = res.Status == StatusOK && !res.Exhausted && res.Index != 0
					}
				}
				if i == dies {
					_ = rh.Close()
					openRouter()
					clientRestarts++
					checkAll(writes)
					break
				}
			}
			var again []write
			for i, ok := range acks {
				if !ok {
					again = append(again, pending[i])
				}
			}
			pending = again
		}
		return len(pending) == 0
	}

	// checkReadYourWrite searches for the vector of id right after a write or a
	// delete of that id was acknowledged, and asserts that the answer reflects
	// it. runOp calls it before it returns, so no other operation touches id in
	// between, and faults change only after runOp returns.
	//
	// With present=true, id has to come first: vecFor gives every id a vector
	// of its own, so id is at distance zero from the query. With present=false,
	// id must not appear at any rank. The search goes through the RouterHost to
	// the leader of each shard, behind the barrier applied >= readIndex (see
	// Node.ReadServable in node.go), so a search that completes reflects every
	// write committed before its read index. One that does not complete,
	// because a message was lost, asserts nothing. readsChecked counts the
	// searches that completed, so that the coverage check can require some.
	checkReadYourWrite := func(id uint64, present bool) {
		// Probe only when id's shard has full quorum at this instant: a scatter
		// gather needs every shard's leg to answer, so an impaired shard just means
		// the read will not complete, which is a non-assertion, not a violation.
		if shardImpaired(sm.ShardFor(id)) {
			return
		}
		opID, oerr := rh.Search(vecFor(id), 1)
		if oerr != nil {
			t.Fatalf("seed %d: read-your-writes search id %d: %v", seed, id, oerr)
		}
		res, done := drivePoll(opID, readCheckBudget)
		if !done || res.Status != StatusOK || res.Exhausted {
			return // did not complete: assert nothing
		}
		if present {
			if len(res.Neighbors) < 1 || res.Neighbors[0].ID != id {
				t.Fatalf("seed %d: read-your-writes id %d: nearest = %+v, want that id at rank 0", seed, id, res.Neighbors)
			}
		} else {
			for _, nb := range res.Neighbors {
				if nb.ID == id {
					t.Fatalf("seed %d: read-your-deletes id %d: still returned in %+v", seed, id, res.Neighbors)
				}
			}
		}
		readsChecked++
	}

	// runOp issues one client operation chosen by the schedule.
	//
	// Writes go only to a shard with no fault, and are repeated until they get
	// an OK. Without that, the oracle could not know what is committed. If only
	// the ack is lost, the cluster has a record the oracle never saw. In a
	// shard without quorum an entry can stay uncommitted and commit later, when
	// the fault ends. With it, the oracle is an exact model of the committed
	// data. Faults still run against the other shard and between writes.
	runOp := func() {
		switch kind := chaos.IntN(10); {
		case kind < 6: // put an id with its deterministic vector
			id := uint64(1 + chaos.IntN(clusterIDRange)) //nolint:gosec // 1+IntN(range) is a small positive int
			if shardImpaired(sm.ShardFor(id)) {
				return
			}
			// Up to three more ids are written at the same time, each one once, so
			// the order in which they commit does not matter.
			ids := []uint64{id}
			for i := others.IntN(4); i > 0; i-- {
				other := uint64(1 + others.IntN(clusterIDRange)) //nolint:gosec // 1+IntN(range) is a small positive int
				if !slices.Contains(ids, other) && !shardImpaired(sm.ShardFor(other)) {
					ids = append(ids, other)
				}
			}
			writes := make([]write, len(ids))
			for i, id := range ids {
				writes[i] = write{id, func() (uint64, error) { return rh.Upsert(id, vecFor(id)) }}
			}
			if reissueUntilOK(writes...) {
				for _, id := range ids {
					oracle[id] = vecFor(id)
				}
				acked += len(ids)
				if len(ids) > 1 {
					together += len(ids)
				}
				if readGen.Float64() < readCheckProb {
					checkReadYourWrite(id, true)
				}
			}
		case kind < 8: // delete an id (a no-op on the store if absent, still an ack)
			id := uint64(1 + chaos.IntN(clusterIDRange)) //nolint:gosec // 1+IntN(range) is a small positive int
			if shardImpaired(sm.ShardFor(id)) {
				return
			}
			if reissueUntilOK(write{id, func() (uint64, error) { return rh.Delete(id) }}) {
				delete(oracle, id)
				acked++
				if readGen.Float64() < readCheckProb {
					checkReadYourWrite(id, false)
				}
			}
		default: // a search interleaved, to drive the read path under chaos
			id := uint64(1 + chaos.IntN(clusterIDRange)) //nolint:gosec // 1+IntN(range) is a small positive int
			opID, oerr := rh.Search(vecFor(id), 1+chaos.IntN(3))
			if oerr != nil {
				t.Fatalf("seed %d: router search: %v", seed, oerr)
			}
			// A mid-chaos search is best effort and not judged here; the healed
			// scatter-gather at quiesce is the oracle. This only exercises the path.
			_, _ = drivePoll(opID, searchBudget)
		}
	}

	injectFault := func() {
		switch chaos.IntN(3) {
		case 0: // partition episode: cut one node against its whole shard, then heal
			if partitioned {
				for _, e := range blockedEdges {
					net.Heal(e[0], e[1])
				}
				blockedEdges = blockedEdges[:0]
				partitioned = false
				return
			}
			v := allIDs[chaos.IntN(len(allIDs))]
			sh := shardOfNode(v)
			dir := chaos.IntN(3) // 0 both directions, 1 outbound only, 2 inbound only
			for _, p := range shardIDs[sh] {
				if p == v {
					continue
				}
				// Cutting v against every shard peer always crosses a leader
				// edge, so heartbeat traffic is dropped and the partition is
				// effective, not a silent no-op on a leaderless pair.
				if dir == 0 || dir == 1 {
					net.Partition(v, p)
					blockedEdges = append(blockedEdges, [2]cluster.NodeID{v, p})
				}
				if dir == 0 || dir == 2 {
					net.Partition(p, v)
					blockedEdges = append(blockedEdges, [2]cluster.NodeID{p, v})
				}
			}
			if len(blockedEdges) > 0 {
				partitioned = true
				partNode = v
				partitions++
			}
		case 1: // crash or restart a node chosen by the schedule
			if downNode == cluster.None {
				crashNode(allIDs[chaos.IntN(len(allIDs))])
			} else {
				restartNode(downNode)
			}
		default: // kill a shard's current leader, or restart the crashed node
			if downNode == cluster.None {
				if v := hostLeaderOf(hosts, shardIDs[chaos.IntN(2)]); v != cluster.None {
					crashNode(v)
				}
			} else {
				restartNode(downNode)
			}
		}
	}

	const chaosRounds = 16
	for range chaosRounds {
		advance()
		if chaos.Float64() < 0.6 {
			runOp()
		}
		if chaos.Float64() < 0.14 {
			injectFault()
		}
	}

	// Quiesce. Restart any crashed node and heal every partition, then drive
	// each shard to convergence within a bounded budget. A shard that will not
	// reconverge is the liveness failure and stops the seed.
	if downNode != cluster.None {
		restartNode(downNode)
	}
	net.HealAll()

	const quiesceBudget = 1500
	converged := false
	for range quiesceBudget {
		advance()
		for _, id := range allIDs {
			apply(id, -1) // the replicas are compared with nothing left to apply
		}
		if hostsConverged(hosts, shardIDs[0]) && hostsConverged(hosts, shardIDs[1]) {
			converged = true
			break
		}
	}
	if !converged {
		t.Fatalf("seed %d: shards did not reconverge after heal within %d rounds", seed, quiesceBudget)
	}

	// (1) Equality of replicas: per shard, every replica present shares its last
	// index and its committed-state hash.
	for sh := range shardIDs {
		if !hostsConverged(hosts, shardIDs[sh]) {
			t.Fatalf("seed %d: shard %d replicas diverge on index or state hash", seed, sh)
		}
	}

	// (2) Observable durability. Every acked id is present with its last value:
	// an exact-vector search against a shard replica returns that id as the
	// nearest neighbor, and each shard holds exactly the ids the oracle maps to
	// it (count via a local enumerate read, k above any shard's live size).
	enumQuery := []float32{1, 0, 0}
	for sh := range shardIDs {
		want := 0
		for id := range oracle {
			if sm.ShardFor(id) == sh {
				want++
			}
		}
		rep := shardIDs[sh][0]
		got, gerr := hosts[rep].Search(enumQuery, clusterIDRange)
		if gerr != nil {
			t.Fatalf("seed %d: shard %d enumerate: %v", seed, sh, gerr)
		}
		if len(got) != want {
			t.Fatalf("seed %d: shard %d holds %d records, oracle maps %d there", seed, sh, len(got), want)
		}
		// As many as expected, and none of them another one.
		for _, nb := range got {
			if _, live := oracle[nb.ID]; !live || sm.ShardFor(nb.ID) != sh {
				t.Fatalf("seed %d: shard %d holds id %d, which the oracle does not map there", seed, sh, nb.ID)
			}
		}
	}
	for id := range oracle {
		rep := shardIDs[sm.ShardFor(id)][0]
		got, gerr := hosts[rep].Search(vecFor(id), 1)
		if gerr != nil {
			t.Fatalf("seed %d: durability search id %d: %v", seed, id, gerr)
		}
		if len(got) != 1 || got[0].ID != id {
			t.Fatalf("seed %d: durability id %d nearest = %+v, want that id", seed, id, got)
		}
	}

	// (3) Scatter-gather. A final search against the RouterHost matches the
	// brute-force top-k over the whole oracle: exact ids in order, distances
	// within 1e-6. The pairwise separation is self-checked first, three orders of
	// magnitude above the value tolerance, so the order is unambiguous by
	// construction; a live set that fails to separate is a vector-generation bug,
	// never a reason to relax the tolerance.
	liveIDs := make([]uint64, 0, len(oracle))
	for id := range oracle {
		liveIDs = append(liveIDs, id)
	}
	slices.Sort(liveIDs)
	if len(liveIDs) > 0 {
		query := []float32{1, 0, 0}
		want := make(map[uint64]float32, len(liveIDs))
		for _, id := range liveIDs {
			want[id] = vector.CosineDistance(query, vecFor(id))
		}
		for i := range liveIDs {
			for j := i + 1; j < len(liveIDs); j++ {
				if math.Abs(float64(want[liveIDs[i]])-float64(want[liveIDs[j]])) <= 1e-3 {
					t.Fatalf("seed %d: oracle separation too small: ids %d and %d at %v and %v",
						seed, liveIDs[i], liveIDs[j], want[liveIDs[i]], want[liveIDs[j]])
				}
			}
		}
		order := append([]uint64(nil), liveIDs...)
		sort.Slice(order, func(a, b int) bool {
			if want[order[a]] != want[order[b]] {
				return want[order[a]] < want[order[b]]
			}
			return order[a] < order[b]
		})
		// On a fabric that loses messages, a lost request or response leaves a
		// part of the search with no answer, and nothing is sent again here, so
		// the search would never end. The harness issues a new one until one
		// completes. That makes up for a lost message only: a search that
		// completes with the wrong contents still fails below.
		res, done := RouteResult{}, false
		for attempt := 0; attempt < 12 && !done; attempt++ {
			opID, serr := rh.Search(query, len(order))
			if serr != nil {
				t.Fatalf("seed %d: scatter search: %v", seed, serr)
			}
			if r, ok := drivePoll(opID, 300); ok && r.Status == StatusOK && !r.Exhausted {
				res, done = r, true
			}
		}
		if !done || res.Index != 0 {
			t.Fatalf("seed %d: scatter-gather search did not complete OK within the retry budget: %+v done=%v", seed, res, done)
		}
		if len(res.Neighbors) != len(order) {
			t.Fatalf("seed %d: scatter returned %d neighbors, want %d", seed, len(res.Neighbors), len(order))
		}
		for i, nb := range res.Neighbors {
			if nb.ID != order[i] {
				t.Fatalf("seed %d: scatter neighbor %d id = %d, oracle %d", seed, i, nb.ID, order[i])
			}
			if math.Abs(float64(nb.Distance)-float64(want[nb.ID])) > 1e-6 {
				t.Fatalf("seed %d: scatter neighbor %d distance = %v, oracle %v", seed, i, nb.Distance, want[nb.ID])
			}
		}
	}

	if herr := rh.Err(); herr != nil {
		t.Fatalf("seed %d: router host poisoned: %v", seed, herr)
	}
	for _, id := range allIDs {
		if herr := hosts[id].Err(); herr != nil {
			t.Fatalf("seed %d: host %d poisoned: %v", seed, id, herr)
		}
	}

	out := clusterSeedOutcome{
		oracleSize:   len(oracle),
		elections:    elections,
		reelections:  reelections,
		partitions:   partitions,
		crashes:      crashes,
		skew:         slices.Max(slices.Collect(maps.Values(ticks))) - slices.Min(slices.Collect(maps.Values(ticks))),
		acked:        acked,
		readsChecked: readsChecked,
		together:     together,
		restarted:    clientRestarts,
		installs:     installs,
		stats:        net.Stats(),
	}
	for _, id := range allIDs {
		out.installs += hosts[id].node.installs
	}
	for sh := range shardIDs {
		out.shardHash[sh] = hosts[shardIDs[sh][0]].StateHash()
	}
	return out
}

// TestClusterDST_Seeded sweeps the distributed harness across many seeds and
// gates on the coverage the schedule actually exercised.
func TestClusterDST_Seeded(t *testing.T) {
	// The number of seeds is 500 by default and 40 with -short, and
	// NAYLAMP_CLUSTER_SEEDS overrides it.
	//
	// NAYLAMP_CLUSTER_SEED names one seed to replay. It is refused here and
	// belongs to TestClusterDST_SeededReplay. If this test took it and
	// skipped the coverage check, a variable left over from an earlier
	// replay would reduce the sweep to one seed, and `go test` without -v
	// would print nothing but ok.
	if env := os.Getenv("NAYLAMP_CLUSTER_SEED"); env != "" {
		t.Fatalf("NAYLAMP_CLUSTER_SEED=%q pins a single seed, which cannot carry the coverage gate: this test IS the gated sweep. Unset it here and run TestClusterDST_SeededReplay for a replay", env)
	}
	seeds := 500
	if testing.Short() {
		seeds = 40
	}
	if env := os.Getenv("NAYLAMP_CLUSTER_SEEDS"); env != "" {
		v, err := strconv.Atoi(env)
		if err != nil || v < 1 {
			t.Fatalf("NAYLAMP_CLUSTER_SEEDS=%q invalid", env)
		}
		seeds = v
	}
	start, end := 1, seeds

	var elections, reelections, partitions, crashes, acked, readsChecked, together, installs, restarted, skew int
	var stats cluster.SimStats
	for s := start; s <= end; s++ {
		oc := runClusterSeed(t, uint64(s))
		elections += oc.elections
		reelections += oc.reelections
		partitions += oc.partitions
		crashes += oc.crashes
		acked += oc.acked
		readsChecked += oc.readsChecked
		together += oc.together
		installs += oc.installs
		restarted += oc.restarted
		skew += oc.skew
		stats.Sent += oc.stats.Sent
		stats.DroppedByFault += oc.stats.DroppedByFault
		stats.Duplicated += oc.stats.Duplicated
		stats.DroppedByPartition += oc.stats.DroppedByPartition
		stats.DroppedNoReceiver += oc.stats.DroppedNoReceiver
	}
	nseeds := end - start + 1

	// The summary prints before the check, so that a run that falls below a
	// floor still shows every counter.
	t.Logf("cluster DST: seeds=%d elections=%d reelections=%d partitions=%d crashes=%d acked=%d together=%d readsChecked=%d installs=%d clientRestarts=%d skew=%d sent=%d dropped=%d dup=%d partitionDrops=%d noReceiver=%d",
		nseeds, elections, reelections, partitions, crashes, acked, together, readsChecked, installs, restarted, skew,
		stats.Sent, stats.DroppedByFault, stats.Duplicated, stats.DroppedByPartition, stats.DroppedNoReceiver)

	// The coverage check. A sweep in which the faults did not happen proves
	// nothing, so every counter has a floor. A floor is a rate per seed and not
	// a total, so it means the same when the number of seeds changes.
	//
	// The sweep depends only on its seeds, so these counters are exact, and a
	// tree that did not change cannot fall below a floor by chance. A change of
	// the schedule can. The tightest floor is the one of crashes, at about half
	// of what the schedule gives.
	//
	// Elections have no floor, because the setup already needs one per shard.
	//
	// The three counters of the fabric are uint64 and the others int. They fit
	// in an int, because a sweep of this size cannot send that many frames.
	floors := []struct {
		name     string
		got      int
		num, den int // floor for a run of n seeds is num*n/den
	}{
		{"re-elections", reelections, 1, 4},
		{"partitions", partitions, 1, 4},
		{"crashes", crashes, 1, 2},
		{"acked writes", acked, 2, 1},
		{"writes in flight together", together, 1, 1},
		{"linearizable reads verified", readsChecked, 1, 2},
		{"snapshots installed", installs, 1, 10},
		{"clients started again", restarted, 1, 4},
		{"ticks between the clocks", skew, 10, 1},
		{"frames dropped by fault", int(stats.DroppedByFault), 10, 1},        //nolint:gosec // bounded by the frames a bounded seed budget emits
		{"frames duplicated", int(stats.Duplicated), 10, 1},                  //nolint:gosec // bounded the same way
		{"frames dropped by partition", int(stats.DroppedByPartition), 2, 1}, //nolint:gosec // bounded the same way
	}

	for _, f := range floors {
		want := f.num * nseeds / f.den
		if want < 1 {
			t.Fatalf("coverage: a sweep of %d seeds is too small to gate: the floor for %s rounds to %d, which no run can fail. Raise NAYLAMP_CLUSTER_SEEDS, or pin a seed with NAYLAMP_CLUSTER_SEED for a replay",
				nseeds, f.name, want)
		}
		if f.got < want {
			t.Fatalf("coverage: %s = %d over %d seeds, below the per-run floor of %d (%d per %d seeds)",
				f.name, f.got, nseeds, want, f.num, f.den)
		}
	}
}

// TestClusterDST_SeededReplay runs again one seed of the sweep, the one
// NAYLAMP_CLUSTER_SEED names, and skips when the variable is not set. It runs
// the same runClusterSeed, so a seed that failed in the sweep fails here in
// the same way. It does not check coverage, because one healthy seed may have
// had no partition at all.
func TestClusterDST_SeededReplay(t *testing.T) {
	env := os.Getenv("NAYLAMP_CLUSTER_SEED")
	if env == "" {
		t.Skip("NAYLAMP_CLUSTER_SEED is unset, so there is no seed to replay")
	}
	v, err := strconv.Atoi(env)
	if err != nil || v < 1 {
		t.Fatalf("NAYLAMP_CLUSTER_SEED=%q invalid", env)
	}
	oc := runClusterSeed(t, uint64(v)) //nolint:gosec // v is a positive seed number, checked above
	t.Logf("cluster DST replay: seed=%d elections=%d reelections=%d partitions=%d crashes=%d acked=%d together=%d readsChecked=%d installs=%d clientRestarts=%d skew=%d sent=%d dropped=%d dup=%d partitionDrops=%d noReceiver=%d",
		v, oc.elections, oc.reelections, oc.partitions, oc.crashes, oc.acked, oc.together, oc.readsChecked, oc.installs, oc.restarted, oc.skew,
		oc.stats.Sent, oc.stats.DroppedByFault, oc.stats.Duplicated, oc.stats.DroppedByPartition, oc.stats.DroppedNoReceiver)
}

// TestClusterDST_DeterministicReplay drives one fixed seed twice and
// requires the same conclusion. Everything the run depends on, the fabric
// generator, the election generators of the nodes and the chaos schedule, is
// a pure function of the seed, so the converged state hash per shard and the
// oracle size must match.
func TestClusterDST_DeterministicReplay(t *testing.T) {
	const seed uint64 = 0x0DDC0FFEE
	a := runClusterSeed(t, seed)
	b := runClusterSeed(t, seed)
	for sh := range 2 {
		if a.shardHash[sh] != b.shardHash[sh] {
			t.Fatalf("shard %d state hash diverged across replays: %x vs %x", sh, a.shardHash[sh], b.shardHash[sh])
		}
	}
	if a.oracleSize != b.oracleSize {
		t.Fatalf("oracle size diverged across replays: %d vs %d", a.oracleSize, b.oracleSize)
	}
}

// TestClusterDST_SilentTargetRecoversByProtocol checks that the router recovers
// a lost frame by sending it again, on the clock of the cluster and without a
// new operation from the caller.
//
// It has a small harness of its own, because the sweep above does not tick
// the RouterHost. Adding that there would change its message history, its
// counters and its hashes.
//
// One replica goes on receiving requests and committing them with its peers,
// but every response it sends to the router is dropped. Only the retransmission
// of the router, driven by Tick, keeps the operation alive until the fault ends
// and one ack arrives. The caller issues one Upsert and never repeats it, so a
// final OK can only come from the protocol.
func TestClusterDST_SilentTargetRecoversByProtocol(t *testing.T) {
	// seed is a runtime var, not a const, so the per-node mix below wraps mod 2^64
	// exactly as runClusterSeed's does with its seed parameter; a const seed would
	// make that multiply a compile-time overflow.
	var seed uint64 = 0x5A1E7

	// A clean fabric except for the mute: latency jitters so deliveries reorder,
	// but nothing is dropped or duplicated at random. That makes the muted leader's
	// ack the only lost frame in the whole run, which isolates the property under
	// test: the op stays open exactly while the mute holds and resolves exactly
	// when a retransmit's ack crosses the healed channel.
	net := cluster.NewSimNet(seed, cluster.SimConfig{MinLatency: 1, MaxLatency: 4})

	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	shard := []cluster.NodeID{1, 2, 3}
	groupCfg := map[cluster.NodeID]cluster.Config{1: cfg, 2: cfg, 3: cfg}

	dirs := map[cluster.NodeID]string{}
	for _, id := range shard {
		dirs[id] = t.TempDir()
	}
	hosts := map[cluster.NodeID]*Host{}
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

	// One election generator per node, seeded apart from the fabric so the two
	// streams never alias, the same discipline runClusterSeed uses.
	nodeSeed := func(id cluster.NodeID) uint64 {
		return seed*0x9E3779B97F4A7C15 + uint64(id)*0x100000001B3
	}
	for _, id := range shard {
		node, err := OpenNode(dirs[id], id, groupCfg[id], 3, testRNG(nodeSeed(id)), NodeOptions{})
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

	// advance is the round of this test, and unlike the one of the sweep it
	// also ticks the RouterHost. net.Clock().Now() is the clock to give it: it
	// moves one tick on every net.Tick, at the pace of the nodes, so the Router
	// times an unanswered attempt out on the same clock the cluster runs on.
	advance := func() {
		tickHosts(t, hosts, shard)
		net.Tick()
		if terr := rh.Tick(net.Clock().Now()); terr != nil {
			t.Fatalf("router host tick: %v", terr)
		}
	}
	// drivePoll spends a bounded round budget waiting for one op to resolve, and
	// because advance ticks rh, the wait itself drives the retransmit.
	drivePoll := func(opID uint64, budget int) (RouteResult, bool) {
		for range budget {
			advance()
			if res, ok := rh.Result(opID); ok {
				return res, true
			}
		}
		return RouteResult{}, false
	}

	// Bring the single shard to an elected leader.
	const electBudget = 600
	leader := cluster.None
	for range electBudget {
		advance()
		if leader = hostLeaderOf(hosts, shard); leader != cluster.None {
			break
		}
	}
	if leader == cluster.None {
		t.Fatalf("shard did not elect a leader within %d rounds", electBudget)
	}

	// Mute the leader toward the router: block only leader -> routerID. The leader
	// still receives client requests (routerID -> leader stays open) and still
	// replicates with its peers (no leader-to-peer edge is touched), so it keeps
	// quorum, commits the write, and holds office; only its ack to the router is
	// lost. Leadership cannot churn out from under the test, because the mute never
	// blocks a heartbeat.
	net.Partition(leader, routerID)

	// One operation, with no reissueUntilOK and no second Upsert: from here the
	// caller only polls. The first attempt reaches the leader, directly or
	// after the NotLeader answer of a follower, the leader commits and answers
	// OK, and the mute drops that OK.
	const writeID uint64 = 7
	vec := vecFor(writeID)
	opID, err := rh.Upsert(writeID, vec)
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}

	// Long enough for at least one retransmission, and well under the limit of
	// 3*len(group) = 9 attempts. Each one goes to the same leader, because the
	// router changes the target of a write only on a NotLeader answer, and none
	// arrives from a muted leader. So the operation cannot resolve while the
	// mute holds, which is what the check below asserts.
	const muteWindow = int(retransmitTimeout)*2 + 20
	for range muteWindow {
		advance()
	}

	// Sub-check, robust rather than fragile: with the mute still up and no random
	// drops in this fabric, the leader's ack is the only lost frame, so the op
	// provably cannot have resolved yet. If it had, the heal below would not be what
	// recovered it and the test would be a false green.
	if res, ok := rh.Result(opID); ok {
		t.Fatalf("op resolved while the leader was muted (%+v); the heal is not what recovered it", res)
	}

	// Heal the leader -> router channel. The write is already committed on the
	// leader, so the next retransmit's reply crosses immediately and carries the
	// commit index.
	net.Heal(leader, routerID)

	// The caller still does nothing but poll. A retransmit emitted after the heal
	// reaches the leader and its ack now lands, flipping the op to a definitive OK.
	// That OK is the protocol recovering a lost frame on its own clock, not the
	// caller re-issuing.
	const recoverBudget = 400
	res, done := drivePoll(opID, recoverBudget)
	if !done {
		t.Fatalf("op did not recover within %d rounds after healing the muted leader", recoverBudget)
	}
	if res.Status != StatusOK || res.Exhausted || res.Index == 0 {
		t.Fatalf("recovered op is not a clean write ack: %+v", res)
	}

	if herr := rh.Err(); herr != nil {
		t.Fatalf("router host poisoned: %v", herr)
	}
	for _, id := range shard {
		if herr := hosts[id].Err(); herr != nil {
			t.Fatalf("host %d poisoned: %v", id, herr)
		}
	}
}

// TestClusterDST_CommittedLogIsFaithful checks that the committed log of every
// shard is a complete record of its final state. It reads the log through
// Node.CommittedCommands, which only reads. It runs a small two-shard cluster
// of real nodes with crashes until it converges, replays the committed commands
// of every replica in index order, and asserts four things: (1) every committed
// id is one the schedule wrote, (2) every id maps to the shard whose log holds
// it, (3) the replay gives the live set of the oracle for that shard, and (4) the
// index of each replica serves exactly what its log replays.
//
// It has a harness of its own, the deterministic pump of the router tests over
// nodes without SimNet, so it does not change the numbers of the sweep.
//
// It does not claim that an operation is in the log exactly once. A log
// entry does not carry the id of the request (see command.go), so a write
// that is repeated or sent again commits a duplicate, and a replay
// overwrites it. The schedule repeats ids on purpose, and a duplicate is not a
// violation.
func TestClusterDST_CommittedLogIsFaithful(t *testing.T) {
	// The number of seeds has a variable of its own, NAYLAMP_FAITHFUL_SEEDS, so
	// that this test and the sweep can be scaled apart: each one takes minutes
	// with -race. The default is 40, and 6 with -short. NAYLAMP_FAITHFUL_SEED,
	// in the singular, replays one seed.
	seeds := 40
	if testing.Short() {
		seeds = 6
	}
	if env := os.Getenv("NAYLAMP_FAITHFUL_SEEDS"); env != "" {
		v, err := strconv.Atoi(env)
		if err != nil || v < 1 {
			t.Fatalf("NAYLAMP_FAITHFUL_SEEDS=%q invalid", env)
		}
		seeds = v
	}
	start, end := 1, seeds
	if env := os.Getenv("NAYLAMP_FAITHFUL_SEED"); env != "" {
		v, err := strconv.Atoi(env)
		if err != nil || v < 1 {
			t.Fatalf("NAYLAMP_FAITHFUL_SEED=%q invalid", env)
		}
		start, end = v, v
	}
	for s := start; s <= end; s++ {
		checkFaithfulSeed(t, uint64(s))
	}
}

// checkFaithfulSeed runs one seed of the log-fidelity audit end to end.
func checkFaithfulSeed(t *testing.T, seed uint64) {
	t.Helper()

	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 4}, {ID: 5}, {ID: 6}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}
	shardIDs := [][]cluster.NodeID{{1, 2, 3}, {4, 5, 6}}
	allIDs := []cluster.NodeID{1, 2, 3, 4, 5, 6}
	groupCfg := map[cluster.NodeID]cluster.Config{1: cfg0, 2: cfg0, 3: cfg0, 4: cfg1, 5: cfg1, 6: cfg1}

	dirs := map[cluster.NodeID]string{}
	for _, id := range allIDs {
		dirs[id] = t.TempDir() // saved per id so a restart recovers from the same store
	}
	restarts := map[cluster.NodeID]uint64{}
	nodes := map[cluster.NodeID]*Node{}

	nodeSeed := func(id cluster.NodeID, gen uint64) uint64 {
		return seed*0x9E3779B97F4A7C15 + uint64(id)*0x100000001B3 + gen
	}
	open := func(id cluster.NodeID) {
		n, err := OpenNode(dirs[id], id, groupCfg[id], 3, testRNG(nodeSeed(id, restarts[id])), NodeOptions{})
		if err != nil {
			t.Fatalf("seed %d: open %d: %v", seed, id, err)
		}
		nodes[id] = n
	}
	for _, id := range allIDs {
		open(id)
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("seed %d: new router: %v", seed, err)
	}

	// commit routes one write to its shard's leader and drives it to a definitive
	// OK ack, re-electing and re-issuing past a transient leaderless window. The
	// pump moves messages but never ticks, so leadership cannot change mid-write;
	// driveUntilLeader before each attempt is what recovers after a crash.
	commit := func(sh int, mk func() (uint64, [][]byte, error)) {
		for range 6 {
			_ = driveUntilLeader(t, nodes, shardIDs[sh], 400)
			opID, frames, oerr := mk()
			if oerr != nil {
				t.Fatalf("seed %d: router op: %v", seed, oerr)
			}
			pumpWithRouter(t, nodes, router, frames, 8000)
			if res, ok := router.Result(opID); ok && res.Status == StatusOK && !res.Exhausted && res.Index != 0 {
				return
			}
		}
		t.Fatalf("seed %d: a write to shard %d never committed", seed, sh)
	}

	shardOf := func(v cluster.NodeID) int {
		for sh := range shardIDs {
			if slices.Contains(shardIDs[sh], v) {
				return sh
			}
		}
		return 0
	}

	oracle := map[uint64][]float32{}
	seen := map[uint64]bool{}
	chaos := testRNG(seed ^ 0xF117DE10F1DE1174)
	downNode := cluster.None

	const rounds = 24
	for range rounds {
		// One client op. Ids repeat across rounds by design, so the same id commits
		// several upsert entries: exactly the idempotent duplicate the checker must
		// tolerate. Writes go only to a shard with every node present: a raw router
		// is never ticked, so a request aimed at a crashed node is dropped with no
		// retransmit and the op would never resolve. Skipping an impaired shard,
		// like the sweep does, keeps the oracle an exact model of what committed.
		id := uint64(1 + chaos.IntN(clusterIDRange)) //nolint:gosec // 1+IntN(range) is a small positive int
		sh := sm.ShardFor(id)
		if downNode == cluster.None || shardOf(downNode) != sh {
			seen[id] = true
			if chaos.IntN(10) < 7 {
				vec := vecFor(id)
				commit(sh, func() (uint64, [][]byte, error) { return router.Upsert(id, vec) })
				oracle[id] = vec
			} else {
				commit(sh, func() (uint64, [][]byte, error) { return router.Delete(id) })
				delete(oracle, id)
			}
		}

		// Single-slot crash chaos: at most one node down at a time, so every shard
		// keeps quorum and the committed log keeps growing under fault.
		if chaos.IntN(10) < 3 {
			if downNode == cluster.None {
				v := allIDs[chaos.IntN(len(allIDs))]
				_ = nodes[v].Close()
				delete(nodes, v)
				downNode = v
			} else {
				restarts[downNode]++
				open(downNode) // recovery is real: OpenNode replays the committed log from disk
				downNode = cluster.None
			}
		}
	}

	// Quiesce: restart any crashed node and drive each shard to convergence, so
	// every present replica has applied the same committed prefix.
	if downNode != cluster.None {
		restarts[downNode]++
		open(downNode)
	}
	for sh := range shardIDs {
		_ = driveUntilLeader(t, nodes, shardIDs[sh], 400)
		if !driveUntilConverged(t, nodes, shardIDs[sh], 3000) {
			t.Fatalf("seed %d: shard %d did not converge", seed, sh)
		}
	}

	// Read the committed log of every replica. Two replicas that converged can
	// differ in a last entry that changes nothing, such as the repeated upsert
	// of a value or the delete of an absent id, because the commit index of a
	// follower can be behind. So what is compared is the state after the
	// replay, and not the log itself.
	//
	// The same replay has to match what the index of the node serves.
	// driveUntilConverged leaves applied equal to commit, so the oracle, the
	// replay and a search have to agree.
	enumQuery := []float32{1, 0, 0}
	for sh := range shardIDs {
		want := map[uint64][]float32{}
		for id, v := range oracle {
			if sm.ShardFor(id) == sh {
				want[id] = v
			}
		}
		for _, id := range shardIDs[sh] {
			cmds, cerr := nodes[id].CommittedCommands()
			if cerr != nil {
				t.Fatalf("seed %d: shard %d node %d committed commands: %v", seed, sh, id, cerr)
			}
			replay := map[uint64][]float32{}
			for _, c := range cmds {
				// (2) Correct sharding: the log of shard sh holds only ids that map there.
				if sm.ShardFor(c.ID) != sh {
					t.Fatalf("seed %d: shard %d node %d committed id %d that maps to shard %d", seed, sh, id, c.ID, sm.ShardFor(c.ID))
				}
				// (1) No phantoms: every committed id is one the schedule wrote.
				if !seen[c.ID] {
					t.Fatalf("seed %d: shard %d node %d committed a phantom id %d the schedule never wrote", seed, sh, id, c.ID)
				}
				switch c.Op {
				case opUpsert:
					replay[c.ID] = c.Vec
				case opDelete:
					delete(replay, c.ID)
				default:
					t.Fatalf("seed %d: shard %d node %d committed an unknown op %d", seed, sh, id, c.Op)
				}
			}
			// (3) The replay reproduces exactly the oracle's live set for
			// this shard, on every replica. Duplicate upserts collapsed to one live
			// value along the way, which is the idempotency the checker relies on.
			if len(replay) != len(want) {
				t.Fatalf("seed %d: shard %d node %d replay holds %d live ids, oracle maps %d there", seed, sh, id, len(replay), len(want))
			}
			for wid, v := range want {
				rv, ok := replay[wid]
				if !ok {
					t.Fatalf("seed %d: shard %d node %d replay is missing acked id %d", seed, sh, id, wid)
				}
				if !sameVec32(rv, v) {
					t.Fatalf("seed %d: shard %d node %d id %d replay vec %v, oracle %v", seed, sh, id, wid, rv, v)
				}
			}

			// (4) The replay has to equal what the index of this replica serves. It
			// is checked on every replica, each one against its own log. A
			// search with k above the number of live ids returns all of them.
			got, gerr := nodes[id].Search(enumQuery, clusterIDRange)
			if gerr != nil {
				t.Fatalf("seed %d: shard %d node %d observable enumerate: %v", seed, sh, id, gerr)
			}
			if len(got) != len(replay) {
				t.Fatalf("seed %d: shard %d node %d observable serves %d ids, log replays %d", seed, sh, id, len(got), len(replay))
			}
			for rid := range replay {
				near, serr := nodes[id].Search(vecFor(rid), 1)
				if serr != nil {
					t.Fatalf("seed %d: shard %d node %d observable search id %d: %v", seed, sh, id, rid, serr)
				}
				if len(near) != 1 || near[0].ID != rid {
					t.Fatalf("seed %d: shard %d node %d observable nearest to id %d = %+v, want that id", seed, sh, id, rid, near)
				}
			}
		}
	}
}

// sameVec32 reports whether two float32 vectors are bit-for-bit equal, which the
// exact round trip through encodeUpsert and decodeCommand preserves.
func sameVec32(a, b []float32) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// TestClusterDST_ReadIndexLinearizableLiteral checks the ReadIndex barrier by
// its numbers. The sweep above checks its effect, that a read reflects the
// writes before it. Here Node.ReadIndex gives the read index R, and the test
// asserts that R >= W, where W is the commit index of a write that landed
// before the read; that applied >= R when the read is served, which is the
// condition of ReadServable; and that the search returns the id.
//
// It runs on a small cluster of real nodes over the deterministic pump.
func TestClusterDST_ReadIndexLinearizableLiteral(t *testing.T) {
	seeds := 8
	if testing.Short() {
		seeds = 3
	}
	for s := 1; s <= seeds; s++ {
		checkReadIndexLiteral(t, uint64(s))
	}
}

// checkReadIndexLiteral runs one seed of the literal read-index audit.
func checkReadIndexLiteral(t *testing.T, seed uint64) {
	t.Helper()

	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(seed*0x100000001B3+uint64(id)), NodeOptions{})
		if err != nil {
			t.Fatalf("seed %d: open %d: %v", seed, id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	lead := driveUntilLeader(t, nodes, ids, 400)
	leader := nodes[lead]

	// A write lands and commits at index W before the read is registered.
	const wid uint64 = 7
	vec := vecFor(wid)
	w, out, err := leader.Upsert(wid, vec)
	if err != nil {
		t.Fatalf("seed %d: upsert on leader %d: %v", seed, lead, err)
	}
	pump(t, nodes, out, 4000)

	// Register a linearizable read on the leader and drive its confirmation round
	// so the read index is recorded in n.reads.
	ctx, rout, err := leader.BeginRead()
	if err != nil {
		t.Fatalf("seed %d: begin read on leader %d: %v", seed, lead, err)
	}
	pump(t, nodes, rout, 4000)

	// R is the read index of the barrier. ReadIndex does not consume the ctx,
	// so ReadServable below still resolves the read.
	r, ok := leader.ReadIndex(ctx)
	if !ok {
		t.Fatalf("seed %d: read index not recorded for ctx %d", seed, ctx)
	}
	// Literal linearizability, half one: the read index is at least the commit
	// index of the write that preceded the read.
	if r < w {
		t.Fatalf("seed %d: read index %d is below the prior write's commit index %d", seed, r, w)
	}

	// Literal linearizability, half two: the read becomes servable only once the
	// applied state has reached R, which is exactly ReadServable's predicate
	// (applied >= R). It should already hold on the leader, which applies as it
	// commits, so ReadServable resolves on the first check; the bounded loop is a
	// guard, not an expectation.
	servable := false
	for range 400 {
		if leader.ReadServable(ctx) {
			servable = true
			break
		}
		pump(t, nodes, tickAll(t, nodes, ids), 4000)
	}
	if !servable {
		t.Fatalf("seed %d: read ctx %d never became servable (applied never reached R=%d)", seed, ctx, r)
	}

	// The observable consequence of the barrier: the served state reflects the
	// write, so a Search returns the written id. This is read-your-writes, now
	// with the index relationship R >= W made literal above.
	got, err := leader.Search(vec, 1)
	if err != nil {
		t.Fatalf("seed %d: served search: %v", seed, err)
	}
	if len(got) != 1 || got[0].ID != wid {
		t.Fatalf("seed %d: served read does not reflect the write: got %+v, want id %d", seed, got, wid)
	}
}
