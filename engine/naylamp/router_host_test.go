package naylamp

import (
	"context"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/cluster/tlstest"
	"naylamp/engine/raft"
)

// clusterTLS mints one certificate authority for a real-TCP test and returns a
// helper that issues each identity's transport material from it. Every node and
// the router in the test therefore trust one authority and present a
// certificate whose common name is their own node id, which is exactly what the
// transport verifies on both sides of every handshake.
func clusterTLS(t *testing.T) func(id cluster.NodeID) cluster.TLSMaterial {
	t.Helper()
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("tls ca: %v", err)
	}
	return func(id cluster.NodeID) cluster.TLSMaterial {
		cert, cerr := ca.NodeCert(uint64(id))
		if cerr != nil {
			t.Fatalf("tls material %d: %v", id, cerr)
		}
		return cluster.TLSMaterial{Cert: cert, CA: ca.Pool()}
	}
}

// TestRouterHost_ClusterOverRealTCP is the first evidence in the repo over real
// sockets: three replicated nodes and a routing client, each on a loopback TCP
// transport driven by a real wall-clock ticker. It is deliberately
// nondeterministic, real time and real sockets, so it proves the wiring holds
// in a production-representative shape; correctness still lives in the seeded
// simulation, never here.
func TestRouterHost_ClusterOverRealTCP(t *testing.T) {
	ids := []cluster.NodeID{1, 2, 3}
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	// One shared CA for the whole cluster: the three nodes and the router each
	// get material for their own id, so mutual TLS admits every peer.
	tlsMat := clusterTLS(t)

	// (a) Three nodes, each a Host over a real loopback TCP transport captured
	// in a map so the test can wire peers by address afterwards.
	hosts := map[cluster.NodeID]*Host{}
	transports := map[cluster.NodeID]*cluster.TCPTransport{}
	for _, id := range ids {
		node, err := OpenNode(t.TempDir(), id, cfg, 3, testRNG(uint64(id)+1600), NodeOptions{})
		if err != nil {
			t.Fatalf("open %d: %v", id, err)
		}
		hid := id
		host, err := NewHost(node, func(h cluster.Handler) cluster.Transport {
			tr, terr := cluster.NewTCPTransport(hid, "127.0.0.1:0", h, tlsMat(hid))
			if terr != nil {
				t.Fatalf("tcp %d: %v", hid, terr)
			}
			transports[hid] = tr
			return tr
		})
		if err != nil {
			t.Fatalf("host %d: %v", id, err)
		}
		hosts[id] = host
	}
	closeHosts := func() {
		for _, id := range ids {
			if h := hosts[id]; h != nil {
				_ = h.Close()
			}
		}
	}
	defer closeHosts()

	// (b) Mutual AddPeer among the three nodes, before any ticker runs, so the
	// first election traffic already has an address to reach.
	for _, from := range ids {
		for _, to := range ids {
			if from != to {
				transports[from].AddPeer(to, transports[to].Addr())
			}
		}
	}

	// (c) One real ticker per host at 5ms. A tick error is published to a
	// buffered channel and the goroutine returns; it never calls t.Fatalf,
	// because it is not the test goroutine.
	stop := make(chan struct{})
	var wg sync.WaitGroup
	var stopOnce sync.Once
	tickErrs := make(chan error, len(ids))
	haltTickers := func() { stopOnce.Do(func() { close(stop); wg.Wait() }) }
	defer haltTickers()
	for _, id := range ids {
		h := hosts[id]
		wg.Go(func() {
			ticker := time.NewTicker(5 * time.Millisecond)
			defer ticker.Stop()
			for {
				select {
				case <-stop:
					return
				case <-ticker.C:
					if err := h.Tick(); err != nil {
						tickErrs <- err
						return
					}
				}
			}
		})
	}

	// (d) Deadline-bounded polling, never blind sleeps. Every turn checks the
	// ticker error channel and each host's poison, failing from the test
	// goroutine.
	var rh *RouterHost
	checkHealth := func() {
		select {
		case err := <-tickErrs:
			t.Fatalf("host ticker error: %v", err)
		default:
		}
		for _, id := range ids {
			if err := hosts[id].Err(); err != nil {
				t.Fatalf("host %d poisoned: %v", id, err)
			}
		}
		if rh != nil {
			if err := rh.Err(); err != nil {
				t.Fatalf("router host poisoned: %v", err)
			}
		}
	}
	pollUntil := func(what string, cond func() bool) {
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			checkHealth()
			if cond() {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		checkHealth()
		if !cond() {
			t.Fatalf("%s not reached within the deadline", what)
		}
	}
	leaderOf := func() cluster.NodeID {
		for _, id := range ids {
			if hosts[id].Role() == raft.RoleLeader {
				return id
			}
		}
		return cluster.None
	}

	var lead cluster.NodeID
	pollUntil("leader election", func() bool {
		lead = leaderOf()
		return lead != cluster.None
	})

	// (e) Build the router with the sitting leader not first, so the first
	// attempt is a follower and the NotLeader redirect is exercised over TCP.
	rotated := rotateSoLeaderNotFirst(cfg.Nodes, lead)
	sm := cluster.ShardMap{Groups: []cluster.Config{{Nodes: rotated}}}
	router, err := NewRouter(routerID, sm)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	var routerTransport *cluster.TCPTransport
	rh, err = NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		tr, terr := cluster.NewTCPTransport(routerID, "127.0.0.1:0", h, tlsMat(routerID))
		if terr != nil {
			t.Fatalf("tcp router: %v", terr)
		}
		routerTransport = tr
		return tr
	})
	if err != nil {
		t.Fatalf("router host: %v", err)
	}
	defer func() {
		if rh != nil {
			_ = rh.Close()
		}
	}()
	// Cross wiring: the router must dial every node, and every node must be able
	// to dial the router back. Without this mutual registration the response is
	// lost in silence and the client hangs.
	for _, id := range ids {
		routerTransport.AddPeer(id, transports[id].Addr())
		transports[id].AddPeer(routerID, routerTransport.Addr())
	}

	// The router needs a clock too, from before its first operation. The first
	// member that it asks may not have heard of the leader yet, and without one
	// it would ask nine times at once and give up. An error stays in rh.Err,
	// which checkHealth reads.
	_ = rh.Tick(1)
	wg.Go(func() {
		ticker := time.NewTicker(5 * time.Millisecond)
		defer ticker.Stop()
		for now := cluster.Tick(2); ; now++ {
			select {
			case <-stop:
				return
			case <-ticker.C:
				if rh.Tick(now) != nil {
					return
				}
			}
		}
	})

	// (f) A write through the router. Its first target is a follower, so this
	// one path already proves the NotLeader redirect over real TCP.
	upOp, err := rh.Upsert(1, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("router host upsert: %v", err)
	}
	var upRes RouteResult
	pollUntil("upsert result", func() bool {
		r, ok := rh.Result(upOp)
		if ok {
			upRes = r
		}
		return ok
	})
	if upRes.Status != StatusOK || upRes.Index == 0 || upRes.Exhausted {
		t.Fatalf("upsert did not complete OK: %+v", upRes)
	}

	// (g) A search through the router finds the one vector written.
	srOp, err := rh.Search([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("router host search: %v", err)
	}
	var srRes RouteResult
	pollUntil("search result", func() bool {
		r, ok := rh.Result(srOp)
		if ok {
			srRes = r
		}
		return ok
	})
	if srRes.Status != StatusOK || srRes.Exhausted || srRes.Index != 0 {
		t.Fatalf("search did not complete OK: %+v", srRes)
	}
	if len(srRes.Neighbors) != 1 || srRes.Neighbors[0].ID != 1 {
		t.Fatalf("search returned the wrong nearest: %+v", srRes.Neighbors)
	}

	// (h) Clean, ordered shutdown: stop the tickers, confirm nothing poisoned,
	// then close the router host and every node host.
	haltTickers()
	if err := rh.Err(); err != nil {
		t.Fatalf("router host poisoned at shutdown: %v", err)
	}
	for _, id := range ids {
		if err := hosts[id].Err(); err != nil {
			t.Fatalf("host %d poisoned at shutdown: %v", id, err)
		}
	}
	if err := rh.Close(); err != nil {
		t.Fatalf("router host close: %v", err)
	}
	for _, id := range ids {
		if err := hosts[id].Close(); err != nil {
			t.Fatalf("host %d close: %v", id, err)
		}
	}
}

// sentFrames is a transport that keeps what it is given and delivers nothing.
type sentFrames struct{ frames [][]byte }

func (s *sentFrames) Send(_ cluster.NodeID, data []byte) error {
	s.frames = append(s.frames, slices.Clone(data))
	return nil
}
func (s *sentFrames) Close() error { return nil }

// waitingHost starts a write over a group of one and returns its host, the id of
// the write, and a function that brings the answer of the replica.
func waitingHost(t *testing.T) (*RouterHost, uint64, func()) {
	t.Helper()
	router, err := NewRouter(routerID, cluster.ShardMap{Groups: []cluster.Config{{Nodes: []cluster.NodeAddr{{ID: 1}}}}})
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	sent := &sentFrames{}
	var deliver cluster.Handler
	rh, err := NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		deliver = h
		return sent
	})
	if err != nil {
		t.Fatalf("router host: %v", err)
	}
	op, err := rh.Upsert(7, []float32{1, 0, 0})
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	_, reqID := decodeReq(t, sent.frames[0])
	answer := mustEncodeRespFrom(t, 1, ClientResponse{ReqID: reqID, Status: StatusOK, Index: 5})
	return rh, op, func() { deliver(1, answer) }
}

// TestRouterHost_WaitEndsWithTheOperation checks when Wait returns, on a clock that
// moves only when nobody has anything to do: at the moment of the answer and not
// after it, at the end of its context, and when the host stops.
func TestRouterHost_WaitEndsWithTheOperation(t *testing.T) {
	const after = 7 * time.Millisecond
	for _, c := range []struct {
		name  string
		limit time.Duration
		then  func(rh *RouterHost, answer func())
		ok    bool
	}{
		{"the answer comes", time.Hour, func(_ *RouterHost, answer func()) { answer() }, true},
		{"nothing comes", after, func(*RouterHost, func()) {}, false},
		{"the host is closed", time.Hour, func(rh *RouterHost, _ func()) { _ = rh.Close() }, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				rh, op, answer := waitingHost(t)
				ctx, cancel := context.WithTimeout(t.Context(), c.limit)
				defer cancel()
				began := time.Now()
				go func() {
					time.Sleep(after)
					c.then(rh, answer)
				}()
				res, ok := rh.Wait(ctx, op)
				if d := time.Since(began); d != after {
					t.Fatalf("Wait returned after %v, want %v", d, after)
				}
				if ok != c.ok || ok && (res.Status != StatusOK || res.Index != 5) {
					t.Fatalf("Wait gives %+v, %t", res, ok)
				}
			})
		})
	}

	t.Run("the answer was there", func(t *testing.T) {
		rh, op, answer := waitingHost(t)
		answer()
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		if res, ok := rh.Wait(ctx, op); !ok || res.Index != 5 {
			t.Fatalf("Wait gives %+v, %t", res, ok)
		}
	})

	t.Run("the operation is over", func(t *testing.T) {
		rh, op, answer := waitingHost(t)
		answer()
		if _, ok := rh.Result(op); !ok {
			t.Fatal("there is no result")
		}
		if res, ok := rh.Wait(t.Context(), op); ok || len(rh.waiting) != 0 {
			t.Fatalf("Wait gives %+v again, and %d are waited for", res, len(rh.waiting))
		}
	})

	t.Run("two wait for it", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			rh, op, answer := waitingHost(t)
			got := make(chan bool, 2)
			for range 2 {
				go func() {
					_, ok := rh.Wait(t.Context(), op)
					got <- ok
				}()
			}
			synctest.Wait()
			answer()
			if a, b := <-got, <-got; a == b {
				t.Fatalf("both of them say %t", a)
			}
		})
	})

	t.Run("one waiter gives up and the other does not", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			rh, op, answer := waitingHost(t)
			ctx, cancel := context.WithTimeout(t.Context(), after)
			defer cancel()
			go func() { _, _ = rh.Wait(ctx, op) }()
			go func() {
				time.Sleep(2 * after)
				answer()
			}()
			began := time.Now()
			if res, ok := rh.Wait(t.Context(), op); !ok || res.Index != 5 || time.Since(began) != 2*after {
				t.Fatalf("Wait gives %+v, %t after %v", res, ok, time.Since(began))
			}
			if n := len(rh.waiting); n != 0 {
				t.Fatalf("%d operations are still waited for", n)
			}
		})
	})
}

// TestRouterHost_WhatNobodyWaitsForEnds has two callers that wait for an
// operation that no node answers, or only one of its two groups, and then stop
// waiting, one after the other. While one of them waits it is sent again. After
// that it is not, and nothing of it stays. With the signal the nodes that did
// not answer it are asked who leads for five seconds more, also when it ended
// before the first question.
func TestRouterHost_WhatNobodyWaitsForEnds(t *testing.T) {
	const wait, asksOn = 2 * retransmitTimeout, longestReturn * defaultProbeTicks
	groups := groupsOf([]cluster.NodeID{1, 2, 3}, []cluster.NodeID{4, 5, 6})
	write := func(rh *RouterHost) (uint64, error) { return rh.Upsert(7, []float32{1, 0, 0}) }
	search := func(rh *RouterHost) (uint64, error) { return rh.Search([]float32{1, 0, 0}, 1) }
	shard := cluster.ShardMap{Groups: groups}.ShardFor(7)
	for _, tc := range []struct {
		name   string
		begin  func(*RouterHost) (uint64, error)
		served bool         // whether the second group answers it
		first  cluster.Tick // for how long both of them wait
		asked  []int        // the groups that are asked after that
	}{
		{"a write", write, false, wait, []int{shard}},
		{"a write that ends soon", write, false, 1, []int{shard}},
		{"a search", search, false, wait, []int{0, 1}},
		{"a search that one group answered", search, true, wait, []int{0}},
	} {
		for _, on := range []bool{false, true} {
			synctest.Test(t, func(t *testing.T) {
				router, err := NewRouterWithOptions(routerID, cluster.ShardMap{Groups: groups}, RouterOptions{ServiceHealth: on})
				if err != nil {
					t.Fatalf("%s: new router: %v", tc.name, err)
				}
				sent := &sentFrames{}
				rh, err := NewRouterHost(router, func(cluster.Handler) cluster.Transport { return sent })
				if err != nil {
					t.Fatalf("%s: router host: %v", tc.name, err)
				}
				op, err := tc.begin(rh)
				if err != nil {
					t.Fatalf("%s: %v", tc.name, err)
				}
				now := cluster.Tick(0)
				goesOut := func(ticks cluster.Tick) (operations int, asked []int) {
					before := len(sent.frames)
					for range ticks {
						now++
						if err := rh.Tick(now); err != nil {
							t.Fatalf("%s: tick %d: %v", tc.name, now, err)
						}
					}
					for _, frame := range sent.frames[before:] {
						env, _ := cluster.DecodeMessage(frame)
						req, err := DecodeClientRequest(env)
						if err != nil {
							t.Fatalf("%s: %v", tc.name, err)
						}
						if req.Op != ReqLeader {
							operations++
						} else if group := int(env.To-1) / 3; !slices.Contains(asked, group) { //nolint:gosec // one of six nodes
							asked = append(asked, group)
						}
					}
					slices.Sort(asked)
					return operations, asked
				}
				if tc.served {
					_, reqID := decodeReq(t, sent.frames[1])
					rh.deliver(4, mustEncodeRespFrom(t, 4, ClientResponse{ReqID: reqID, Status: StatusOK}))
				}
				var leave [2]context.CancelFunc
				for k := range leave {
					ctx, cancel := context.WithCancel(t.Context())
					leave[k] = cancel
					go func() {
						if res, ok := rh.Wait(ctx, op); ok {
							t.Errorf("%s, the signal %t: caller %d has the result %+v", tc.name, on, k, res)
						}
					}()
				}
				synctest.Wait()
				for k := range leave {
					if n, _ := goesOut(tc.first); n > 0 != (tc.first > 1) {
						t.Errorf("%s, the signal %t: when %d of 2 callers have stopped waiting it goes out %d times", tc.name, on, k, n)
					}
					leave[k]()
					synctest.Wait()
				}
				if n := len(rh.waiting) + len(router.ops) + len(router.searchOps) + len(router.pending) + len(router.results); n != 0 {
					t.Errorf("%s, the signal %t: when nobody waits for it something of it stays", tc.name, on)
				}
				want := tc.asked
				if !on {
					want = nil
				}
				for _, ticks := range []cluster.Tick{wait, asksOn - wait - 2*defaultProbeTicks, 2*defaultProbeTicks - 1} {
					if n, asked := goesOut(ticks); n != 0 || !slices.Equal(asked, want) {
						t.Errorf("%s, the signal %t: when nobody waits for it, it goes out %d times, and the groups %d are asked who leads, want %d", tc.name, on, n, asked, want)
					}
				}
				if n, asked := goesOut(2 * asksOn); n != 0 || len(asked) != 0 {
					t.Errorf("%s, the signal %t: five seconds after that it goes out %d times, and the groups %d are asked who leads", tc.name, on, n, asked)
				}
			})
		}
	}
}
