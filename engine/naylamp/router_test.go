package naylamp

import (
	"errors"
	"math"
	"slices"
	"sort"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/persist"
	"naylamp/engine/vector"
)

// routerID is the fake coordinator identity the router speaks as: it is a
// member of no shard group, so a node never confuses its traffic with a peer's.
const routerID cluster.NodeID = 90

// pumpWithRouter drains a queue like pump, routing node-to-node frames and
// delivering any frame addressed to the router into router.HandleMessage,
// enqueuing whatever it re-emits. Frames for an absent destination are dropped.
func pumpWithRouter(t *testing.T, nodes map[cluster.NodeID]*Node, router *Router, seed [][]byte, budget int) {
	t.Helper()
	queue := append([][]byte(nil), seed...)
	for steps := 0; steps < budget && len(queue) > 0; steps++ {
		data := queue[0]
		queue = queue[1:]
		env, err := cluster.DecodeMessage(data)
		if err != nil {
			t.Fatalf("decode envelope: %v", err)
		}
		if env.To == routerID {
			out, herr := router.HandleMessage(data)
			if herr != nil {
				t.Fatalf("router handle: %v", herr)
			}
			queue = append(queue, out...)
			continue
		}
		queue = append(queue, route(t, nodes, data)...)
	}
}

// pumpCollectFramesTo drains a queue like pump, routing node-to-node frames but
// collecting (not delivering) every frame addressed to dest, so a test can hold
// a response frame and deliver it to the router itself, more than once.
func pumpCollectFramesTo(t *testing.T, nodes map[cluster.NodeID]*Node, seed [][]byte, dest cluster.NodeID, budget int) [][]byte {
	t.Helper()
	var collected [][]byte
	queue := append([][]byte(nil), seed...)
	for steps := 0; steps < budget && len(queue) > 0; steps++ {
		data := queue[0]
		queue = queue[1:]
		env, err := cluster.DecodeMessage(data)
		if err != nil {
			t.Fatalf("decode envelope: %v", err)
		}
		if env.To == dest {
			collected = append(collected, data)
			continue
		}
		queue = append(queue, route(t, nodes, data)...)
	}
	return collected
}

// decodeReq returns the destination and request id of one emitted request
// frame, so a test can assert where the router aimed and under which id.
func decodeReq(t *testing.T, frame []byte) (cluster.NodeID, uint64) {
	t.Helper()
	env, err := cluster.DecodeMessage(frame)
	if err != nil {
		t.Fatalf("decode envelope: %v", err)
	}
	req, err := DecodeClientRequest(env)
	if err != nil {
		t.Fatalf("decode request: %v", err)
	}
	return env.To, req.ReqID
}

// mustEncodeRespFrom frames a client response from a target back to the router.
func mustEncodeRespFrom(t *testing.T, from cluster.NodeID, resp ClientResponse) []byte {
	t.Helper()
	frame, err := EncodeClientResponse(from, routerID, resp)
	if err != nil {
		t.Fatalf("encode response: %v", err)
	}
	return frame
}

// rotateSoLeaderNotFirst returns the group's nodes with the leader moved to the
// end, so the first target is guaranteed to be a follower.
func rotateSoLeaderNotFirst(nodes []cluster.NodeAddr, lead cluster.NodeID) []cluster.NodeAddr {
	out := make([]cluster.NodeAddr, 0, len(nodes))
	var leadAddr cluster.NodeAddr
	for _, n := range nodes {
		if n.ID == lead {
			leadAddr = n
			continue
		}
		out = append(out, n)
	}
	return append(out, leadAddr)
}

// leaderAtIndex returns the group's nodes rearranged so the leader sits at pos,
// with the other members keeping their relative order around it.
func leaderAtIndex(nodes []cluster.NodeAddr, lead cluster.NodeID, pos int) []cluster.NodeAddr {
	others := make([]cluster.NodeAddr, 0, len(nodes)-1)
	var leadAddr cluster.NodeAddr
	for _, n := range nodes {
		if n.ID == lead {
			leadAddr = n
			continue
		}
		others = append(others, n)
	}
	out := make([]cluster.NodeAddr, 0, len(nodes))
	out = append(out, others[:pos]...)
	out = append(out, leadAddr)
	out = append(out, others[pos:]...)
	return out
}

func TestRouter_WritesLandOnTheirShard(t *testing.T) {
	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 2}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}

	n1, err := OpenNode(t.TempDir(), 1, cfg0, 3, testRNG(1), NodeOptions{})
	if err != nil {
		t.Fatalf("open 1: %v", err)
	}
	n2, err := OpenNode(t.TempDir(), 2, cfg1, 3, testRNG(2), NodeOptions{})
	if err != nil {
		t.Fatalf("open 2: %v", err)
	}
	nodes := map[cluster.NodeID]*Node{1: n1, 2: n2}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()
	if !tickToLeader(t, n1, 40) {
		t.Fatalf("node 1 never took office")
	}
	if !tickToLeader(t, n2, 40) {
		t.Fatalf("node 2 never took office")
	}

	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	// Find the first id that routes to each shard without hardcoding the hash.
	var id0, id1 uint64
	found0, found1 := false, false
	for cand := uint64(1); cand < 100000 && (!found0 || !found1); cand++ {
		switch sm.ShardFor(cand) {
		case 0:
			if !found0 {
				id0, found0 = cand, true
			}
		case 1:
			if !found1 {
				id1, found1 = cand, true
			}
		}
	}
	if !found0 || !found1 {
		t.Fatalf("could not find ids for both shards")
	}

	op0, frames, err := router.Upsert(id0, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert shard 0: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	if res, ok := router.Result(op0); !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("shard-0 upsert did not complete OK: %+v ok=%v", res, ok)
	}

	op1, frames, err := router.Upsert(id1, []float32{0, 1, 0})
	if err != nil {
		t.Fatalf("upsert shard 1: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	if res, ok := router.Result(op1); !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("shard-1 upsert did not complete OK: %+v ok=%v", res, ok)
	}

	// Each write landed on its own shard's node.
	if got, err := n1.Search([]float32{1, 0, 0}, 1); err != nil || len(got) != 1 || got[0].ID != id0 {
		t.Fatalf("shard-0 write not on node 1: %+v err=%v", got, err)
	}
	if got, err := n2.Search([]float32{0, 1, 0}, 1); err != nil || len(got) != 1 || got[0].ID != id1 {
		t.Fatalf("shard-1 write not on node 2: %+v err=%v", got, err)
	}
	// And nowhere else: the other shard's node does not hold it.
	if got, err := n2.Search([]float32{1, 0, 0}, 1); err != nil || (len(got) != 0 && got[0].ID == id0) {
		t.Fatalf("shard-0 id leaked into node 2: %+v err=%v", got, err)
	}
	if got, err := n1.Search([]float32{0, 1, 0}, 1); err != nil || (len(got) != 0 && got[0].ID == id1) {
		t.Fatalf("shard-1 id leaked into node 1: %+v err=%v", got, err)
	}
}

func TestRouter_RedirectFollowsTheHint(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1100), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	lead := driveUntilLeader(t, nodes, ids, 300)
	if !driveUntilConverged(t, nodes, ids, 300) {
		t.Fatalf("cluster did not converge")
	}

	// One shard whose group is rotated so its first target is a follower and the
	// leader is the last of the three: the hint of the first answer has to take
	// the second attempt to the leader. A router that went to the next member
	// instead would get there too, one attempt later.
	rotated := rotateSoLeaderNotFirst(cfg.Nodes, lead)
	if rotated[2].ID != lead {
		t.Fatalf("rotation did not leave the leader last: %+v, leader %v", rotated, lead)
	}
	sm := cluster.ShardMap{Groups: []cluster.Config{{Nodes: rotated}}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	if res, ok := router.Result(op); !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("redirected upsert did not complete OK: %+v ok=%v", res, ok)
	}
	if router.reqSeq != 2 {
		t.Fatalf("the upsert took %d attempts, want 2: the hint of the first answer names the leader", router.reqSeq)
	}
}

func TestRouter_HintlessRetryIsBoundedAndRecovers(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1200), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	// No election has happened: every node is a follower with no known leader,
	// so every response is NotLeader with a zero hint. The router cycles the
	// group and exhausts a bounded budget of three passes.
	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	res, ok := router.Result(op)
	if !ok || !res.Exhausted || res.Status != StatusNotLeader {
		t.Fatalf("hintless retry did not exhaust to NotLeader: %+v ok=%v", res, ok)
	}
	// The budget is a promise: exactly three passes over three nodes.
	if router.reqSeq != 9 {
		t.Fatalf("exhaust used %d attempts, want exactly 9", router.reqSeq)
	}

	// The router is healthy after an exhaust: once a leader exists a new
	// operation completes.
	_ = driveUntilLeader(t, nodes, ids, 300)
	op, frames, err = router.Upsert(8, []float32{0, 1, 0})
	if err != nil {
		t.Fatalf("second upsert: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	if res, ok := router.Result(op); !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("router not healthy after exhaust: %+v ok=%v", res, ok)
	}
}

func TestRouter_TerminalAnswersAndStaleResponses(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1300), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	lead := driveUntilLeader(t, nodes, ids, 300)
	if !driveUntilConverged(t, nodes, ids, 300) {
		t.Fatalf("cluster did not converge")
	}
	// Leader at index 1: index 0 is a follower (so the first target redirects),
	// and the group's next target after index 0 is the leader itself.
	group := leaderAtIndex(cfg.Nodes, lead, 1)
	if group[0].ID == lead || group[1].ID != lead {
		t.Fatalf("group not arranged with the leader at index 1: %+v lead=%d", group, lead)
	}
	sm := cluster.ShardMap{Groups: []cluster.Config{{Nodes: group}}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	// (a) A wrong-dimension upsert is terminal InvalidArgument, not exhausted.
	opBad, frames, err := router.Upsert(7, []float32{1, 0})
	if err != nil {
		t.Fatalf("bad-dim upsert: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	res, ok := router.Result(opBad)
	if !ok || res.Status != StatusInvalidArgument || res.Exhausted {
		t.Fatalf("bad-dim not terminal InvalidArgument: %+v ok=%v", res, ok)
	}
	// (b) Result is one-shot.
	if _, ok := router.Result(opBad); ok {
		t.Fatalf("Result returned a consumed op a second time")
	}

	// (c) A valid upsert held back from the cluster. A crafted NotReady retries
	// the same target under a new request id.
	opLive, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("valid upsert: %v", err)
	}
	if len(frames) != 1 {
		t.Fatalf("first attempt emitted %d frames, want 1", len(frames))
	}
	target1, reqID1 := decodeReq(t, frames[0])
	out, err := router.HandleMessage(mustEncodeRespFrom(t, target1, ClientResponse{ReqID: reqID1, Status: StatusNotReady}))
	if err != nil {
		t.Fatalf("not-ready handle: %v", err)
	}
	if len(out) != 1 {
		t.Fatalf("not-ready re-emitted %d frames, want 1", len(out))
	}
	target2, reqID2 := decodeReq(t, out[0])
	if target2 != target1 {
		t.Fatalf("not-ready retried target %d, want the same %d", target2, target1)
	}
	if reqID2 == reqID1 {
		t.Fatalf("retry reused request id %d", reqID1)
	}

	// (d) A NotLeader with an out-of-group hint advances to the next target in
	// the group, never chasing the bogus hint.
	out, err = router.HandleMessage(mustEncodeRespFrom(t, target2, ClientResponse{ReqID: reqID2, Status: StatusNotLeader, Leader: 77}))
	if err != nil {
		t.Fatalf("not-leader handle: %v", err)
	}
	if len(out) != 1 {
		t.Fatalf("not-leader re-emitted %d frames, want 1", len(out))
	}
	target3, reqID3 := decodeReq(t, out[0])
	if target3 == 77 {
		t.Fatalf("router chased an out-of-group hint to 77")
	}
	if want := group[1].ID; target3 != want {
		t.Fatalf("router advanced to %d, want the next target %d", target3, want)
	}
	if reqID3 == reqID2 {
		t.Fatalf("advance reused request id %d", reqID2)
	}

	// (e) Deliver the live attempt to the cluster by hand, collecting the
	// router-bound responses so the terminal OK can be delivered twice. target3
	// is the leader, so it commits and acks with an index.
	respFrames := pumpCollectFramesTo(t, nodes, out, routerID, 4000)
	if len(respFrames) == 0 {
		t.Fatalf("no response reached the router")
	}
	reout, err := router.HandleMessage(respFrames[0])
	if err != nil {
		t.Fatalf("ok handle: %v", err)
	}
	if len(reout) != 0 {
		t.Fatalf("terminal ok re-emitted %d frames", len(reout))
	}
	res, ok = router.Result(opLive)
	if !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("live attempt did not complete OK: %+v ok=%v", res, ok)
	}
	// The same response delivered again is a stale duplicate: ignored, and the
	// consumed result does not reappear.
	reout, err = router.HandleMessage(respFrames[0])
	if err != nil {
		t.Fatalf("stale response errored: %v", err)
	}
	if reout != nil {
		t.Fatalf("stale response re-emitted %d frames", len(reout))
	}
	if _, ok := router.Result(opLive); ok {
		t.Fatalf("consumed result reappeared after a stale response")
	}
}

func TestRouter_ScatterGatherMatchesBruteForceOracle(t *testing.T) {
	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 2}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}

	n1, err := OpenNode(t.TempDir(), 1, cfg0, 3, testRNG(1), NodeOptions{})
	if err != nil {
		t.Fatalf("open 1: %v", err)
	}
	n2, err := OpenNode(t.TempDir(), 2, cfg1, 3, testRNG(2), NodeOptions{})
	if err != nil {
		t.Fatalf("open 2: %v", err)
	}
	nodes := map[cluster.NodeID]*Node{1: n1, 2: n2}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()
	if !tickToLeader(t, n1, 40) {
		t.Fatalf("node 1 never took office")
	}
	if !tickToLeader(t, n2, 40) {
		t.Fatalf("node 2 never took office")
	}

	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	vec := func(id uint64) []float32 { return []float32{1, float32(id) * 0.15, 0.2} }
	for id := uint64(1); id <= 10; id++ {
		op, frames, uerr := router.Upsert(id, vec(id))
		if uerr != nil {
			t.Fatalf("upsert %d: %v", id, uerr)
		}
		pumpWithRouter(t, nodes, router, frames, 4000)
		if res, ok := router.Result(op); !ok || res.Status != StatusOK || res.Index == 0 {
			t.Fatalf("upsert %d not OK: %+v ok=%v", id, res, ok)
		}
	}

	// Oracle: the exact cosine distance to every id, computed independently of
	// the index. This is cross evidence, two calculation paths agreeing on the
	// order, not a copy of the index's own answer.
	query := []float32{1, 0, 0}
	want := make(map[uint64]float32, 10)
	for id := uint64(1); id <= 10; id++ {
		want[id] = vector.CosineDistance(query, vec(id))
	}
	// Soundness self-check before asserting anything: the pairwise separation is
	// three orders of magnitude above the value tolerance, so the oracle order is
	// unambiguous by construction and no last-ulp divergence between formulas can
	// flip a pair.
	for i := uint64(1); i <= 10; i++ {
		for j := i + 1; j <= 10; j++ {
			if math.Abs(float64(want[i])-float64(want[j])) <= 1e-3 {
				t.Fatalf("oracle separation too small: ids %d and %d at %v and %v", i, j, want[i], want[j])
			}
		}
	}
	// Oracle order: ascending distance, ties broken by ascending id.
	order := make([]uint64, 0, 10)
	for id := uint64(1); id <= 10; id++ {
		order = append(order, id)
	}
	sort.Slice(order, func(a, b int) bool {
		if want[order[a]] != want[order[b]] {
			return want[order[a]] < want[order[b]]
		}
		return order[a] < order[b]
	})

	checkTopK := func(k int) {
		op, frames, serr := router.Search(query, k)
		if serr != nil {
			t.Fatalf("search k=%d: %v", k, serr)
		}
		pumpWithRouter(t, nodes, router, frames, 4000)
		res, ok := router.Result(op)
		if !ok || res.Status != StatusOK || res.Exhausted || res.Index != 0 {
			t.Fatalf("search k=%d did not complete OK: %+v ok=%v", k, res, ok)
		}
		bound := min(k, 10)
		if len(res.Neighbors) != bound {
			t.Fatalf("search k=%d returned %d neighbors, want %d", k, len(res.Neighbors), bound)
		}
		for i := range bound {
			nb := res.Neighbors[i]
			// (a) exact ids in the oracle's order.
			if nb.ID != order[i] {
				t.Fatalf("k=%d neighbor %d id = %d, oracle %d", k, i, nb.ID, order[i])
			}
			// (b) the served distance matches the oracle within a wide tolerance:
			// the index serves distances through a cosine fast path with norms
			// cached in float32 whose arithmetic differs from the direct
			// computation in the low bits (observed deviation on the order of
			// 3e-8); the tolerance bounds that deviation with wide margin and any
			// real distance bug breaks it, while the exact id order is the
			// property scatter-gather promises.
			if math.Abs(float64(nb.Distance)-float64(want[nb.ID])) > 1e-6 {
				t.Fatalf("k=%d neighbor %d distance = %v, oracle %v", k, i, nb.Distance, want[nb.ID])
			}
		}
	}
	checkTopK(5)
	checkTopK(50)
}

func TestRouter_SearchFollowsRedirectAndConfirms(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1400), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	lead := driveUntilLeader(t, nodes, ids, 300)
	vectors := map[uint64][]float32{1: {1, 0, 0}, 2: {0, 1, 0}, 3: {0, 0, 1}}
	for id := uint64(1); id <= 3; id++ {
		_, out, err := nodes[lead].Upsert(id, vectors[id])
		if err != nil {
			t.Fatalf("upsert %d: %v", id, err)
		}
		pump(t, nodes, out, 4000)
	}
	if !driveUntilConverged(t, nodes, ids, 300) {
		t.Fatalf("cluster did not converge")
	}

	// One shard rotated so the first target is a follower: the search leg is
	// redirected to the leader, and its ReadIndex round confirms through pump.
	rotated := rotateSoLeaderNotFirst(cfg.Nodes, lead)
	if rotated[0].ID == lead {
		t.Fatalf("rotation left the leader first")
	}
	sm := cluster.ShardMap{Groups: []cluster.Config{{Nodes: rotated}}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Search([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	res, ok := router.Result(op)
	if !ok || res.Status != StatusOK || res.Exhausted {
		t.Fatalf("redirected search did not complete OK: %+v ok=%v", res, ok)
	}
	if len(res.Neighbors) != 1 || res.Neighbors[0].ID != 1 {
		t.Fatalf("search returned the wrong nearest: %+v", res.Neighbors)
	}
}

func TestRouter_SearchExhaustRetiresWholeOp(t *testing.T) {
	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 2}, {ID: 3}, {ID: 4}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}

	n1, err := OpenNode(t.TempDir(), 1, cfg0, 3, testRNG(1), NodeOptions{})
	if err != nil {
		t.Fatalf("open 1: %v", err)
	}
	nodes := map[cluster.NodeID]*Node{1: n1}
	shard1 := []cluster.NodeID{2, 3, 4}
	for _, id := range shard1 {
		n, oerr := OpenNode(t.TempDir(), id, cfg1, 3, testRNG(uint64(id)+1500), NodeOptions{})
		if oerr != nil {
			t.Fatalf("open %d: %v", id, oerr)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()
	if !tickToLeader(t, n1, 40) {
		t.Fatalf("node 1 never took office")
	}
	// Shard 1 is left without an election: every node a follower, hint zero.

	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Search([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	res, ok := router.Result(op)
	if !ok || !res.Exhausted || res.Status != StatusNotLeader {
		t.Fatalf("shard-1 leg did not exhaust the whole op: %+v ok=%v", res, ok)
	}

	// The router is healthy after an exhaust: once shard 1 has a leader a new
	// search completes. That shard holds no data, so an empty neighbor list is
	// correct; the asserted property is the status.
	_ = driveUntilLeader(t, nodes, shard1, 300)
	op, frames, err = router.Search([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("second search: %v", err)
	}
	pumpWithRouter(t, nodes, router, frames, 4000)
	res, ok = router.Result(op)
	if !ok || res.Status != StatusOK || res.Exhausted {
		t.Fatalf("router not healthy after exhaust: %+v ok=%v", res, ok)
	}
}

func TestRouter_SearchGuardsAndRetries(t *testing.T) {
	cfg0 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	cfg1 := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 4}, {ID: 5}, {ID: 6}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg0, cfg1}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	// A valid search fans out exactly one frame per shard, in shard order.
	_, frames, err := router.Search([]float32{1, 0, 0}, 3)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if len(frames) != len(sm.Groups) {
		t.Fatalf("search emitted %d frames, want %d (one per shard)", len(frames), len(sm.Groups))
	}
	// The fan-out order is part of the determinism contract: shard 0 first,
	// each leg aimed at its group's index zero.
	to0, _ := decodeReq(t, frames[0])
	to1, _ := decodeReq(t, frames[1])
	if to0 != 1 || to1 != 4 {
		t.Fatalf("fan-out order wrong: frames to %d and %d, want 1 then 4", to0, to1)
	}

	// (a) A NotReady on the first leg retries the same target under a new id.
	target1, reqID1 := decodeReq(t, frames[0])
	out, err := router.HandleMessage(mustEncodeRespFrom(t, target1, ClientResponse{ReqID: reqID1, Status: StatusNotReady}))
	if err != nil {
		t.Fatalf("not-ready handle: %v", err)
	}
	if len(out) != 1 {
		t.Fatalf("not-ready re-emitted %d frames, want 1", len(out))
	}
	target2, reqID2 := decodeReq(t, out[0])
	if target2 != target1 {
		t.Fatalf("not-ready retried target %d, want the same %d", target2, target1)
	}
	if reqID2 == reqID1 {
		t.Fatalf("retry reused request id %d", reqID1)
	}

	// (b) A StatusOK carrying a nonzero index on a search leg is a crossed write
	// ack: fatal.
	if _, berr := router.HandleMessage(mustEncodeRespFrom(t, target2, ClientResponse{ReqID: reqID2, Status: StatusOK, Index: 5})); berr == nil {
		t.Fatalf("a search-leg OK with a nonzero index was accepted")
	}

	// (c) A non-positive k is rejected locally, without registering an operation.
	before := router.opSeq
	opID, cframes, cerr := router.Search([]float32{1, 0, 0}, 0)
	if !errors.Is(cerr, ErrInvalidArgument) {
		t.Fatalf("k=0 error = %v, want ErrInvalidArgument", cerr)
	}
	if opID != 0 || cframes != nil {
		t.Fatalf("k=0 registered an operation: opID=%d frames=%v", opID, cframes)
	}
	if router.opSeq != before {
		t.Fatalf("k=0 advanced the op counter from %d to %d", before, router.opSeq)
	}

	// (d) So is what no message can carry: more neighbors than fit in a response,
	// or a vector wider than any node accepts.
	wide := make([]float32, persist.MaxDims+1)
	for what, start := range map[string]func() (uint64, [][]byte, error){
		"k over the limit": func() (uint64, [][]byte, error) { return router.Search([]float32{1, 0, 0}, MaxNeighbors+1) },
		"a wide query":     func() (uint64, [][]byte, error) { return router.Search(wide, 1) },
		"a wide vector":    func() (uint64, [][]byte, error) { return router.Upsert(1, wide) },
	} {
		if _, _, derr := start(); !errors.Is(derr, ErrInvalidArgument) {
			t.Fatalf("%s: got %v, want ErrInvalidArgument", what, derr)
		}
		if router.opSeq != before {
			t.Fatalf("%s advanced the op counter from %d to %d", what, before, router.opSeq)
		}
	}
	if _, _, derr := router.Search(wide[1:], MaxNeighbors); derr != nil {
		t.Fatalf("the widest query and the most neighbors: %v", derr)
	}
}

func TestRouter_RetransmitOnTimeout(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	if len(frames) != 1 {
		t.Fatalf("first attempt emitted %d frames, want 1", len(frames))
	}
	target1, reqID1 := decodeReq(t, frames[0])
	// The first attempt spent one of nine tries (three passes over three nodes).
	if got := router.ops[op].attemptsLeft; got != 8 {
		t.Fatalf("after the first attempt attemptsLeft = %d, want 8", got)
	}

	// A tick short of the budget does not retransmit: the attempt was stamped at
	// tick 0 and is not yet old enough.
	if out, terr := router.Tick(retransmitTimeout - 1); terr != nil || len(out) != 0 {
		t.Fatalf("early tick retransmitted: out=%d err=%v", len(out), terr)
	}
	if got := router.ops[op].attemptsLeft; got != 8 {
		t.Fatalf("early tick spent an attempt: attemptsLeft = %d, want 8", got)
	}

	// A tick at the budget retransmits once: a fresh request id to the same
	// target, and one more attempt spent.
	out, terr := router.Tick(retransmitTimeout)
	if terr != nil {
		t.Fatalf("tick: %v", terr)
	}
	if len(out) != 1 {
		t.Fatalf("timeout retransmitted %d frames, want 1", len(out))
	}
	target2, reqID2 := decodeReq(t, out[0])
	if target2 != target1 {
		t.Fatalf("retransmit aimed at %d, want the same target %d", target2, target1)
	}
	if reqID2 == reqID1 {
		t.Fatalf("retransmit reused request id %d", reqID1)
	}
	if got := router.ops[op].attemptsLeft; got != 7 {
		t.Fatalf("retransmit did not spend an attempt: attemptsLeft = %d, want 7", got)
	}

	// The live attempt (reqID2) is acknowledged: the op resolves OK.
	if o, herr := router.HandleMessage(mustEncodeRespFrom(t, target2, ClientResponse{ReqID: reqID2, Status: StatusOK, Index: 5})); herr != nil || o != nil {
		t.Fatalf("ok handle: out=%v err=%v", o, herr)
	}
	res, ok := router.Result(op)
	if !ok || res.Status != StatusOK || res.Index != 5 || res.Exhausted {
		t.Fatalf("retransmitted op did not resolve OK: %+v ok=%v", res, ok)
	}

	// The retransmission consumed the superseded attempt (reqID1), so a late
	// reply for it is a stale duplicate: it is dropped, and the operation
	// cannot resolve a second time.
	if o, herr := router.HandleMessage(mustEncodeRespFrom(t, target1, ClientResponse{ReqID: reqID1, Status: StatusOK, Index: 5})); herr != nil || o != nil {
		t.Fatalf("stale reply for the superseded attempt: out=%v err=%v", o, herr)
	}
	if _, ok := router.Result(op); ok {
		t.Fatalf("op resolved a second time after a stale reply")
	}
}

// TestRouter_WaitsAsLongAsTheLastOneTook has a node that takes long to answer.
// An attempt is sent again when it has waited for twice as long as the last one
// of its kind that the node served, or as one that it answered after that, and
// for RetransmitTicks at least. The answer to an attempt that was sent again,
// or that nobody waits for, says how long it took and does nothing else.
func TestRouter_WaitsAsLongAsTheLastOneTook(t *testing.T) {
	for _, tc := range []struct {
		name  string
		lines []line
	}{
		{"longer, and then quick again", []line{
			{1, "write", "1 write"}, {51, "", "1 write"}, {80, "1 serves 1", ""}, // 79 ticks
			{51 + 2*79, "", "1 write"}, {300, "1 serves 2", ""}, {400, "1 serves 3", "by 1"}, // and 249, and 191
			{401, "write", "1 write"}, {401 + 2*191, "", "1 write"}, {784, "1 serves", "by 1"}, // and 1
			{785, "write", "1 write"}, {785 + 50, "", "1 write"}, {836, "1 serves", "by 1"},
		}},
		{"a search waits as long as a write did, until it is known how long a search takes", []line{
			{1, "write", "1 write"}, {41, "1 serves", "by 1"}, {42, "search", "1 search"}, {42 + 2*40, "", "1 search"}, {150, "1 serves 2", ""},
			{122 + 2*108, "", "1 search"}, {339, "1 serves", "by 1"}, {340, "search", "1 search"}, {340 + 50, "", "1 search"}, {391, "1 serves", "by 1"},
		}},
		{"and a write as long as a search did", []line{
			{1, "search", "1 search"}, {41, "1 serves", "by 1"}, {42, "write", "1 write"}, {42 + 2*40, "", "1 write"}, {123, "1 serves", "by 1"},
			{124, "write", "1 write"}, {124 + 50, "", "1 write"}, {175, "1 serves", "by 1"},
		}},
		{"a search that took long counts for a write that comes after it, and not once a write was quick", []line{
			{1, "write", "1 write"}, {2, "1 serves", "by 1"}, {3, "search", "1 search"}, {43, "1 serves", "by 1"},
			{44, "write", "1 write"}, {44 + 2*40, "", "1 write"}, {125, "1 serves", "by 1"}, {126, "write", "1 write"}, {126 + 50, "", "1 write"}, {177, "1 serves", "by 1"},
		}},
		{"and a write that took long for a search, which goes on waiting as long as the last one of its kind", []line{
			{1, "search", "1 search"}, {2, "1 serves", "by 1"}, {3, "write", "1 write"}, {43, "1 serves", "by 1"},
			{44, "search", "1 search"}, {74, "1 serves", "by 1"}, {75, "write", "1 write"}, {76, "1 serves", "by 1"},
			{77, "search", "1 search"}, {77 + 2*30, "", "1 search"}, {138, "1 serves", "by 1"},
		}},
		{"and as long as one that it sent on after that", []line{
			{1, "write", "1 write"}, {2, "1 serves", "by 1"}, {3, "write", "1 write"}, {53, "", "1 write"}, {73, "1 sends 2 to 0", ""}, // 70 ticks
			{53 + 2*70, "", "1 write"}, {194, "1 serves", "by 1"}, {195, "write", "1 write"}, {195 + 50, "", "1 write"}, {246, "1 serves", "by 1"},
		}},
		{"but one that it sends on at once does not hide a write that took long", []line{
			{1, "write", "1 write"}, {41, "1 serves", "by 1"}, {42, "write", "1 write"}, {43, "1 sends to 0", ""}, {44, "", "1 write"},
			{44 + 2*40, "", "1 write"}, {125, "1 serves", "by 1"},
		}},
		{"nor a search", []line{
			{1, "search", "1 search"}, {41, "1 serves", "by 1"}, {42, "search", "1 search"}, {43, "1 sends to 0", ""}, {44, "", "1 search"},
			{44 + 2*40, "", "1 search"}, {125, "1 serves", "by 1"},
		}},
		{"the answer to an operation that was given up says it too", []line{
			{1, "write", "1 write"}, {51, "", "1 write"}, {101, "", "1 write"}, {151, "", "given up"}, {161, "1 serves 3", ""}, // 60 ticks
			{162, "write", "1 write"}, {162 + 2*60, "", "1 write"}, {283, "1 serves", "by 1"},
		}},
		{"one that took more than a minute says nothing", []line{
			{1, "write", "1 write"}, {51, "", "1 write"}, {101, "", "1 write"}, {151, "", "given up"},
			{6002, "1 serves 1", ""}, {6003, "write", "1 write"}, {6003 + 50, "", "1 write"},
			{6060, "1 serves 3", ""}, {6060 + 6001, "", "1 write"}, {12_062, "1 serves", "by 1"},
		}},
		{"nor one that it did not serve, when a minute went by since", []line{
			{1, "write", "1 write"}, {51, "", "1 write"}, {71, "1 sends 1 to 0", ""}, {51 + 2*70, "", "1 write"}, {191 + 2*70, "", "given up"},
			{71 + 6001, "write", "1 write"}, {6072 + 50, "", "1 write"}, {6123, "1 serves", "by 1"},
		}},
		{"and how long one took says nothing after another one", []line{
			{1, "write", "1 write"}, {41, "1 serves", "by 1"}, {5961, "write", "1 write"}, {5961 + 2*40, "", "1 write"},
			{6041 + 50, "", "1 write"}, {6092, "1 serves", "by 1"},
		}},
	} {
		s := newScript(t, tc.name, groupsOf([]cluster.NodeID{1}), RouterOptions{})
		s.play(tc.lines...)
	}
}

// TestSends_When asks when a request went out, with several in a tick and ticks
// with none. Nothing is known of an id that did not go out yet, nor of the ones
// of more than a minute ago.
func TestSends_When(t *testing.T) {
	var s sends
	first := map[cluster.Tick]uint64{}
	id := uint64(700)
	for now := cluster.Tick(1); now <= 20_000; now += 1 + now%3 {
		first[now] = id
		for range 1 + now%4 {
			s.add(id, now)
			id++
		}
		if len(s.ids) != len(s.ticks) || cluster.Tick(len(s.ids)) > forgetTicks+1 {
			t.Fatalf("at tick %d it keeps %d ids and %d ticks", now, len(s.ids), len(s.ticks))
		}
		for _, ago := range []cluster.Tick{0, 1, 3, 100, forgetTicks, forgetTicks + 3} {
			if at, went := now-ago, first[now-ago]; went != 0 {
				want := at
				if ago > forgetTicks {
					want = 0
				}
				for n := range uint64(1 + at%4) {
					if got := s.when(went + n); got != want {
						t.Fatalf("at tick %d, id %d went out at %d, and it says %d, want %d", now, went+n, at, got, want)
					}
				}
			}
		}
		if got := s.when(id); got != 0 {
			t.Fatalf("at tick %d, id %d did not go out yet, and it says %d", now, id, got)
		}
	}
}

// TestRouter_ForgetsWhatTook numbers the requests of a router anew. An answer
// to one of before says nothing any more.
func TestRouter_ForgetsWhatTook(t *testing.T) {
	s := newScript(t, "numbered anew", groupsOf([]cluster.NodeID{1}), RouterOptions{FirstRequest: 5000})
	s.play(line{1, "write", "1 write"}, line{51, "", "1 write"}, line{52, "1 serves", "by 1"})
	s.router.NumberFrom(10)
	s.play(line{200, "1 serves 1", ""}, line{201, "write", "1 write"}, line{251, "", "1 write"})
}

func TestRouter_TimeoutRespectsExhaustion(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	if len(frames) != 1 {
		t.Fatalf("first attempt emitted %d frames, want 1", len(frames))
	}

	// Nothing ever answers. Each tick past the budget burns exactly one attempt.
	// The budget is three passes over three nodes, nine attempts: one spent on
	// the first emit, eight retransmits burn the rest, and the next tick finds
	// nothing left and retires the op as exhausted.
	now := cluster.Tick(0)
	var lastOut [][]byte
	for step := range 20 {
		now += retransmitTimeout
		out, terr := router.Tick(now)
		if terr != nil {
			t.Fatalf("tick %d: %v", step, terr)
		}
		lastOut = out
		if _, done := router.results[op]; done {
			break
		}
	}

	res, ok := router.Result(op)
	if !ok || !res.Exhausted {
		t.Fatalf("timeouts did not retire the op as exhausted: %+v ok=%v", res, ok)
	}
	// The exhausting tick emits no frame, and the budget holds: the first emit
	// plus eight retransmits is exactly nine attempts, never an unbounded stream.
	if len(lastOut) != 0 {
		t.Fatalf("the exhausting tick still emitted %d frames", len(lastOut))
	}
	if router.reqSeq != 9 {
		t.Fatalf("exhaust used %d attempts, want exactly 9", router.reqSeq)
	}

	// A further tick is a no-op: the op is gone, nothing re-emits, no panic.
	now += retransmitTimeout
	if out, terr := router.Tick(now); terr != nil || len(out) != 0 {
		t.Fatalf("tick after exhaust re-emitted: out=%d err=%v", len(out), terr)
	}
}

func TestRouter_DropsForeignOrigin(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	if len(frames) != 1 {
		t.Fatalf("first attempt emitted %d frames, want 1", len(frames))
	}
	target1, reqID1 := decodeReq(t, frames[0])

	// Another member of the group answers under the right request id. It is
	// not the node this attempt was aimed at, so the reply is dropped as
	// stale: nothing is sent again, nothing resolves, and the attempt stays
	// live for its real target.
	foreign := cluster.NodeID(2)
	if target1 == foreign {
		foreign = 3
	}
	out, herr := router.HandleMessage(mustEncodeRespFrom(t, foreign, ClientResponse{ReqID: reqID1, Status: StatusOK, Index: 5}))
	if herr != nil {
		t.Fatalf("foreign-origin handle errored: %v", herr)
	}
	if out != nil {
		t.Fatalf("foreign-origin reply re-emitted %d frames", len(out))
	}
	if _, ok := router.Result(op); ok {
		t.Fatalf("a reply from the wrong origin resolved the op")
	}

	// The same reply from the correct target does resolve it: a right-origin
	// reply passes exactly as before, so the check is additive.
	out, herr = router.HandleMessage(mustEncodeRespFrom(t, target1, ClientResponse{ReqID: reqID1, Status: StatusOK, Index: 5}))
	if herr != nil {
		t.Fatalf("correct-origin handle errored: %v", herr)
	}
	if out != nil {
		t.Fatalf("terminal ok re-emitted %d frames", len(out))
	}
	res, ok := router.Result(op)
	if !ok || res.Status != StatusOK || res.Index != 5 || res.Exhausted {
		t.Fatalf("correct-origin reply did not resolve OK: %+v ok=%v", res, ok)
	}
}

func TestRouter_TickWithoutPendingIsNoop(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	sm := cluster.ShardMap{Groups: []cluster.Config{cfg}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}

	// No operation is in flight: a tick, even a large one, emits nothing and does
	// not panic.
	out, terr := router.Tick(1000)
	if terr != nil {
		t.Fatalf("tick on an idle router: %v", terr)
	}
	if out != nil {
		t.Fatalf("idle tick emitted %d frames", len(out))
	}

	// It stays a no-op after an op has fully resolved and left no pending attempt
	// behind.
	op, frames, err := router.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	target, reqID := decodeReq(t, frames[0])
	if _, herr := router.HandleMessage(mustEncodeRespFrom(t, target, ClientResponse{ReqID: reqID, Status: StatusOK, Index: 5})); herr != nil {
		t.Fatalf("ok handle: %v", herr)
	}
	if res, ok := router.Result(op); !ok || res.Status != StatusOK {
		t.Fatalf("op did not resolve OK: %+v ok=%v", res, ok)
	}
	if out, terr := router.Tick(2000); terr != nil || out != nil {
		t.Fatalf("tick after a resolved op re-emitted: out=%v err=%v", out, terr)
	}
}

// TestRouter_TwoViewsReqIDCollisionDropsStale checks the origin of a reply
// with two real rotated views. A client that rotates its view builds a new
// Router. When both number their requests from one, the first operation of each
// goes out with request id 1, and a late reply to the old view meets the same id
// in the new one. The check env.From != held.target drops it: its origin is the
// target of the old view, which the rotation makes a different node from the
// target of the new one.
//
// It runs on real Nodes through the deterministic pump, with no SimNet, no
// clock and no goroutines, so the collision happens in the same way every time.
func TestRouter_TwoViewsReqIDCollisionDropsStale(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	nodes := map[cluster.NodeID]*Node{}
	for _, id := range ids {
		n, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1600), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		nodes[id] = n
	}
	defer func() {
		for _, n := range nodes {
			_ = n.Close()
		}
	}()

	lead := driveUntilLeader(t, nodes, ids, 300)
	if !driveUntilConverged(t, nodes, ids, 300) {
		t.Fatalf("cluster did not converge")
	}

	// View A puts the leader at index 0, so its first target is the leader and the
	// response it captures is a genuine committed ok. View B is that same group
	// rotated one position, mirroring the demo's rotateNodes(g, 1): the leader
	// leaves index 0 and a follower takes its place, so View B's first target is a
	// different node than View A's. That difference is exactly what makes the drop
	// observable, because the stale reply carries View A's target as its origin,
	// which is not View B's target, so the guard fires deterministically no matter
	// which node won the election.
	viewA := leaderAtIndex(cfg.Nodes, lead, 0)
	if viewA[0].ID != lead {
		t.Fatalf("view A did not put the leader first: %+v lead=%d", viewA, lead)
	}
	viewB := make([]cluster.NodeAddr, len(viewA))
	for i := range viewA {
		viewB[i] = viewA[(i+1)%len(viewA)]
	}
	if viewB[0].ID == lead {
		t.Fatalf("rotation left the leader first in view B: %+v", viewB)
	}

	const id uint64 = 7
	vec := []float32{1, 0, 0}

	// View A: a fresh Router. Its first attempt is emitted under request id 1 and
	// aimed at the leader.
	routerA, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: viewA}}})
	if err != nil {
		t.Fatalf("new router A: %v", err)
	}
	_, framesA, err := routerA.Upsert(id, vec)
	if err != nil {
		t.Fatalf("view A upsert: %v", err)
	}
	if len(framesA) != 1 {
		t.Fatalf("view A first attempt emitted %d frames, want 1", len(framesA))
	}
	targetA, reqIDA := decodeReq(t, framesA[0])
	if reqIDA != 1 {
		t.Fatalf("view A first request id = %d, want 1", reqIDA)
	}
	if targetA != lead {
		t.Fatalf("view A aimed at %d, want the leader %d", targetA, lead)
	}

	// Drive View A's attempt into the real cluster but collect the router-bound
	// responses instead of delivering them, so the committed ok is held back and
	// can be replayed at View B later. View A is then abandoned without Close,
	// exactly as the demo abandons a rotated-away view, its pending id-1 attempt
	// still live and forever unanswered.
	staleFrames := pumpCollectFramesTo(t, nodes, framesA, routerID, 4000)
	if len(staleFrames) == 0 {
		t.Fatalf("no response from view A reached the router")
	}
	stale := staleFrames[0]
	staleEnv, err := cluster.DecodeMessage(stale)
	if err != nil {
		t.Fatalf("decode stale response: %v", err)
	}
	staleResp, err := DecodeClientResponse(staleEnv)
	if err != nil {
		t.Fatalf("decode stale client response: %v", err)
	}
	// The captured reply is View A's own committed ok: it comes from the leader
	// (View A's target) and carries the colliding request id 1.
	if staleEnv.From != lead || staleResp.ReqID != 1 {
		t.Fatalf("stale reply is not view A's committed reply: from=%d reqID=%d, want from=%d reqID=1", staleEnv.From, staleResp.ReqID, lead)
	}
	if staleResp.Status != StatusOK || staleResp.Index == 0 {
		t.Fatalf("stale reply is not a committed ok: %+v", staleResp)
	}

	// View B: a second fresh Router over the rotated group. It too starts reqSeq at
	// zero, so its first attempt collides on request id 1, and it is aimed at a
	// follower, not the leader. Do not pump it yet: its id-1 attempt must stay live
	// so the stale reply lands on it.
	routerB, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: viewB}}})
	if err != nil {
		t.Fatalf("new router B: %v", err)
	}
	opB, framesB, err := routerB.Upsert(id, vec)
	if err != nil {
		t.Fatalf("view B upsert: %v", err)
	}
	if len(framesB) != 1 {
		t.Fatalf("view B first attempt emitted %d frames, want 1", len(framesB))
	}
	targetB, reqIDB := decodeReq(t, framesB[0])
	if reqIDB != 1 {
		t.Fatalf("view B first request id = %d, want 1", reqIDB)
	}
	if reqIDB != reqIDA {
		t.Fatalf("the two views did not collide: view A id %d, view B id %d", reqIDA, reqIDB)
	}
	// The rotation kept the targets apart, so the stale reply's origin is foreign
	// to View B's live attempt: this is the precondition that makes the guard fire.
	if targetB == targetA {
		t.Fatalf("both views aimed at the same node %d, so the drop is not observable", targetB)
	}

	// The stale reply of View A, from the leader and with request id 1, arrives
	// at View B, whose live attempt with id 1 is aimed at a follower. env.From
	// != held.target, so it is dropped: nothing is sent again, and it does not
	// resolve the operation of View B.
	out, err := routerB.HandleMessage(stale)
	if err != nil {
		t.Fatalf("view B handling the stale reply errored: %v", err)
	}
	if out != nil {
		t.Fatalf("the stale reply re-emitted %d frames", len(out))
	}
	if res, ok := routerB.Result(opB); ok {
		t.Fatalf("the stale cross-view reply resolved view B's op: %+v", res)
	}

	// The guard is additive: View B's operation still resolves through its own
	// legitimate path. Pump it into the cluster; the follower redirects to the
	// leader, which commits and acks, and the op completes OK.
	pumpWithRouter(t, nodes, routerB, framesB, 4000)
	res, ok := routerB.Result(opB)
	if !ok || res.Status != StatusOK || res.Index == 0 || res.Exhausted {
		t.Fatalf("view B's op did not resolve OK through its own target: %+v ok=%v", res, ok)
	}
}

// TestRouter_LateAnswerToAnEarlierRouter is about two routers with the same id,
// one after the other, as in a client that is started again. The first one ended
// without its answer, and the answer comes when the second waits for another
// operation on the same node. When both number their requests from one, the
// second takes it and reports a write that no node has. The first case shows
// that, and is why RouterOptions.FirstRequest is there. With numbers of its own
// the second drops it, and its operation goes on waiting.
func TestRouter_LateAnswerToAnEarlierRouter(t *testing.T) {
	sm := cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}}}}}
	for _, c := range []struct {
		name  string
		opts  RouterOptions
		first uint64
		taken bool
	}{
		{"numbered from one", RouterOptions{}, 1, true},
		{"numbers of its own", RouterOptions{FirstRequest: 1 << 40}, 1 << 40, false},
	} {
		earlier, err := NewRouter(routerID, sm)
		if err != nil {
			t.Fatalf("new router: %v", err)
		}
		_, frames, err := earlier.Upsert(101, []float32{1, 0, 0})
		if err != nil {
			t.Fatalf("upsert of the earlier router: %v", err)
		}
		target, reqID := decodeReq(t, frames[0])
		late := mustEncodeRespFrom(t, target, ClientResponse{ReqID: reqID, Status: StatusOK, Index: 5})

		router, err := NewRouterWithOptions(routerID, sm, c.opts)
		if err != nil {
			t.Fatalf("%s: new router: %v", c.name, err)
		}
		op, frames, err := router.Upsert(102, []float32{0, 1, 0})
		if err != nil {
			t.Fatalf("%s: upsert: %v", c.name, err)
		}
		again, own := decodeReq(t, frames[0])
		if again != target || own != c.first {
			t.Fatalf("%s: the attempt went to node %d as request %d, want node %d and request %d", c.name, again, own, target, c.first)
		}
		if out, herr := router.HandleMessage(late); herr != nil || out != nil {
			t.Fatalf("%s: the late answer gave %d frames and %v", c.name, len(out), herr)
		}
		if res, ok := router.Result(op); ok != c.taken {
			t.Errorf("%s: after the late answer the operation has the result %+v (%v), want one: %v", c.name, res, ok, c.taken)
		}
		if c.taken {
			continue
		}
		if _, herr := router.HandleMessage(mustEncodeRespFrom(t, target, ClientResponse{ReqID: own, Status: StatusOK, Index: 6})); herr != nil {
			t.Fatalf("%s: its own answer: %v", c.name, herr)
		}
		if res, ok := router.Result(op); !ok || res.Status != StatusOK || res.Index != 6 {
			t.Errorf("%s: its own answer gave %+v (%v), want the index 6", c.name, res, ok)
		}
	}
}

// TestRouter_WaitsForALeader ticks a router whose group answers every attempt at
// once, and has the group find a leader after each number of ticks that an
// election can take. The operation has to be served soon after, and not be given
// up before. When there is never a leader it ends, with its attempts spread.
func TestRouter_WaitsForALeader(t *testing.T) {
	const electionTicks = 10              // the default of raft; an election starts within twice as much
	const waits = 1 + 2 + 4 + 8 + 10 + 10 // the ticks before each attempt but the first three
	noLeader := func(cluster.NodeID, cluster.Tick) ClientResponse {
		return ClientResponse{Status: StatusNotLeader}
	}
	for _, write := range []bool{true, false} {
		res, at, attempts := routeAlone(t, write, noLeader)
		if !res.Exhausted || res.Status != StatusNotLeader || attempts != 9 || at != waits {
			t.Errorf("write %v, never a leader: %+v at tick %d after %d attempts, want it given up at tick %d after 9", write, res, at, attempts, waits)
		}
		for elected := cluster.Tick(1); elected <= 3*electionTicks; elected++ {
			for what, before := range map[string]func(cluster.NodeID, cluster.Tick) ClientResponse{
				"no hint": noLeader,
				"a lost leader that the others name": func(member cluster.NodeID, _ cluster.Tick) ClientResponse {
					if member == 2 {
						return ClientResponse{Status: StatusNotLeader}
					}
					return ClientResponse{Status: StatusNotLeader, Leader: 2}
				},
				"a leader that is not ready": func(member cluster.NodeID, _ cluster.Tick) ClientResponse {
					if member == 3 {
						return ClientResponse{Status: StatusNotReady}
					}
					return ClientResponse{Status: StatusNotLeader, Leader: 3}
				},
			} {
				res, at, _ := routeAlone(t, write, func(member cluster.NodeID, now cluster.Tick) ClientResponse {
					switch {
					case now < elected:
						return before(member, now)
					case member == 3 && write:
						return ClientResponse{Status: StatusOK, Index: 1}
					case member == 3:
						return ClientResponse{Status: StatusOK}
					}
					return ClientResponse{Status: StatusNotLeader, Leader: 3}
				})
				if res.Exhausted || res.Status != StatusOK || at > elected+electionTicks {
					t.Errorf("write %v, %s for %d ticks: %+v at tick %d", write, what, elected, res, at)
				}
			}
		}
	}
}

// routeAlone runs one write or one search on a router over one group of three
// members, which answer every attempt at once with what answer says. It returns
// the result, the tick at which it came, and how many attempts were made.
func routeAlone(t *testing.T, write bool, answer func(cluster.NodeID, cluster.Tick) ClientResponse) (RouteResult, cluster.Tick, uint64) {
	t.Helper()
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}}})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	if _, err := router.Tick(1); err != nil {
		t.Fatalf("tick: %v", err)
	}
	var op uint64
	var frames [][]byte
	if write {
		op, frames, err = router.Upsert(7, []float32{1, 0, 0})
	} else {
		op, frames, err = router.Search([]float32{1, 0, 0}, 1)
	}
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	for now := range cluster.Tick(1000) {
		if now > 0 {
			if frames, err = router.Tick(now + 1); err != nil {
				t.Fatalf("tick: %v", err)
			}
		}
		for len(frames) > 0 {
			member, req := decodeReq(t, frames[0])
			resp := answer(member, now)
			resp.ReqID = req
			more, err := router.HandleMessage(mustEncodeRespFrom(t, member, resp))
			if err != nil {
				t.Fatalf("answer: %v", err)
			}
			frames = append(frames[1:], more...)
		}
		if res, ok := router.Result(op); ok {
			return res, now, router.reqSeq
		}
	}
	t.Fatal("the operation did not end in 1000 ticks")
	return RouteResult{}, 0, 0
}

// TestRouter_AsksTheLastLeaderFirst serves a write and a search from a member
// that is not the first of its group. The next operation has to go straight to
// it, on that shard and on no other.
func TestRouter_AsksTheLastLeaderFirst(t *testing.T) {
	groups := []cluster.Config{
		{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}},
		{Nodes: []cluster.NodeAddr{{ID: 4}, {ID: 5}, {ID: 6}}},
	}
	leaders := map[cluster.NodeID]cluster.NodeID{1: 3, 2: 3, 3: 3, 4: 5, 5: 5, 6: 5}
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: groups})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	// run answers every frame until none is left, and returns who was asked.
	run := func(write bool, frames [][]byte, err error) (asked []cluster.NodeID) {
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		for len(frames) > 0 {
			member, req := decodeReq(t, frames[0])
			asked = append(asked, member)
			resp := ClientResponse{ReqID: req, Status: StatusOK}
			if write {
				resp.Index = 1
			}
			if member != leaders[member] {
				resp = ClientResponse{ReqID: req, Status: StatusNotLeader, Leader: leaders[member]}
			}
			more, err := router.HandleMessage(mustEncodeRespFrom(t, member, resp))
			if err != nil {
				t.Fatalf("answer: %v", err)
			}
			frames = append(frames[1:], more...)
		}
		return asked
	}
	upsert := func(id uint64) (bool, [][]byte, error) {
		_, frames, err := router.Upsert(id, []float32{1, 0, 0})
		return true, frames, err
	}
	search := func() (bool, [][]byte, error) {
		_, frames, err := router.Search([]float32{1, 0, 0}, 1)
		return false, frames, err
	}
	want := func(what string, got []cluster.NodeID, want ...cluster.NodeID) {
		t.Helper()
		if !slices.Equal(got, want) {
			t.Errorf("%s asked %v, want %v", what, got, want)
		}
	}
	first := uint64(1) // an id of the first shard
	for router.shards.ShardFor(first) != 0 {
		first++
	}
	want("the first write", run(upsert(first)), 1, 3)
	want("the second write", run(upsert(first)), 3)
	want("the first search", run(search()), 3, 4, 5)
	want("the second search", run(search()), 3, 5)
}

// TestRouter_HeldLegsOfOneSearch parks both legs of a search until the same
// tick, and has the first one find that it has no attempts left. It retires the
// search then, and the other leg has to be left alone.
func TestRouter_HeldLegsOfOneSearch(t *testing.T) {
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}}}, {Nodes: []cluster.NodeAddr{{ID: 2}}}}})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	if _, err := router.Tick(1); err != nil {
		t.Fatalf("tick: %v", err)
	}
	opID, frames, err := router.Search([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	for _, frame := range frames {
		target, reqID := decodeReq(t, frame)
		if _, err := router.HandleMessage(mustEncodeRespFrom(t, target, ClientResponse{ReqID: reqID, Status: StatusNotReady})); err != nil {
			t.Fatalf("the answer of %d: %v", target, err)
		}
	}
	legs := router.searchOps[opID].legs
	if len(legs) != 2 || legs[0].holdUntil != 2 || legs[1].holdUntil != 2 {
		t.Fatalf("the legs are %+v, want two that are parked until tick 2", legs)
	}
	legs[0].attemptsLeft = 0
	if frames, err := router.Tick(2); err != nil || len(frames) != 0 {
		t.Fatalf("tick: %d frames, %v; want none", len(frames), err)
	}
	if res, ok := router.Result(opID); !ok || !res.Exhausted {
		t.Errorf("the result is %+v (%t), want a search that is given up", res, ok)
	}
}
