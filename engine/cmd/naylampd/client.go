package main

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/naylamp"
)

// clientID is this client's identity on the fabric. It is a member of no shard
// group, so a node never confuses its traffic with a peer's, and it is the id a
// node must be told with -client so it can dial the client back.
const clientID cluster.NodeID = 90

// reemitInterval is how long the client waits for a result before re-emitting on
// a rotated view. It is short enough to recover a lost response within a human
// scale deadline, and long enough that a healthy operation resolves inside one
// window without a redundant re-emission.
const reemitInterval = 400 * time.Millisecond

// groupFlag accumulates repeated -group values, one shard each, in order.
type groupFlag []string

func (g *groupFlag) String() string { return strings.Join(*g, ";") }

func (g *groupFlag) Set(v string) error {
	*g = append(*g, v)
	return nil
}

// runClient runs a routing operation over mutual TLS, or the same one -count times
// over the same connections, and exits: status 0 when the result is StatusOK,
// status 1 when an operation failed (the deadline elapsed, a poisoned router, or a
// terminal non-OK status), and status 2 when none was sent: a usage error, bad TLS
// material, or a listen address that this process cannot take. A script can then
// tell a cluster that did not serve an operation from one that was not asked.
//
// It is not interactive: the operation is chosen by -op and its arguments, the
// result is printed to stdout in a parseable form, and there is no REPL and no
// stdin. Within the deadline the operation is re-emitted on a rotated view every
// reemitInterval, because the transport is at-most-once: a response that is lost,
// or a member that says nothing, would otherwise use up the whole deadline.
func runClient(args []string) {
	fs := flag.NewFlagSet("client", flag.ExitOnError)
	var listen, op, vecArg string
	var groups groupFlag
	var id uint64
	var k, dim, count int
	var deadline, tick time.Duration
	var serviceHealth, timing bool
	fs.StringVar(&listen, "listen", "", "this client's own listen address host:port (required)")
	fs.Var(&groups, "group", "one shard as id=addr,id=addr (repeatable, at least one required)")
	fs.StringVar(&op, "op", "", "operation: put, del, or search (required)")
	fs.Uint64Var(&id, "id", 0, "vector id for put and del")
	fs.StringVar(&vecArg, "vec", "", "vector as f,f,f for put and search")
	fs.IntVar(&k, "k", 10, "number of neighbors to return for search")
	fs.IntVar(&dim, "dim", 3, "vector dimension")
	fs.DurationVar(&deadline, "deadline", 5*time.Second, "deadline for the operation's result")
	fs.BoolVar(&serviceHealth, "service-health", false, "drive a continuous ticked load over one rotating router; off by default, one feature with the node -service-health, so enable both or neither")
	fs.BoolVar(&timing, "timing", false, "print one timing line per operation to stdout, after the result; off by default, and off means byte-identical output")
	fs.IntVar(&count, "count", 1, "how many times to run the operation, one after another, each with its own deadline, up to the first that fails; under -service-health, how many the load issues within the deadline")
	fs.DurationVar(&tick, "tick", 10*time.Millisecond, "logical tick period, matching the node -tick")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: naylampd client -listen ADDR -group id=addr,... -op OP [args]")
		fs.PrintDefaults()
		fmt.Fprintln(os.Stderr, "TLS material is read from NAYLAMP_TLS_CERT, NAYLAMP_TLS_KEY, and NAYLAMP_TLS_CA")
	}
	_ = fs.Parse(args)

	if listen == "" || len(groups) == 0 || op == "" {
		fmt.Fprintln(os.Stderr, "client: -listen, at least one -group, and -op are required")
		fs.Usage()
		os.Exit(2)
	}

	// Validated before the network so a usage error costs nothing on the wire and
	// exits 2, not 1.
	if count < 1 {
		fmt.Fprintln(os.Stderr, "client: -count must be at least 1")
		os.Exit(2)
	}

	// The load of -service-health has its own reporting and does not time
	// individual operations, so accepting -timing there would take the flag and
	// print nothing. A flag that is silently ignored is worse than one that is
	// rejected.
	if timing && serviceHealth {
		fmt.Fprintln(os.Stderr, "client: -timing does not apply under -service-health; that load reports its own tally, not per-operation times")
		os.Exit(2)
	}

	// Validate the operation and its arguments before touching the network, so a
	// usage error costs nothing on the wire and exits 2, not 1.
	emit, describe, verr := buildOp(op, id, vecArg, k, dim)
	if verr != nil {
		fmt.Fprintf(os.Stderr, "client: %v\n", verr)
		os.Exit(2)
	}

	parsed := make([][]nodeAddr, 0, len(groups))
	for i, g := range groups {
		nodes, perr := parseNodeList(g)
		if perr != nil {
			fmt.Fprintf(os.Stderr, "client: bad -group %d (%q): %v\n", i, g, perr)
			os.Exit(2)
		}
		if len(nodes) == 0 {
			fmt.Fprintf(os.Stderr, "client: empty -group %d\n", i)
			os.Exit(2)
		}
		parsed = append(parsed, nodes)
	}

	mat, err := tlsMaterialFromEnv()
	if err != nil {
		fmt.Fprintf(os.Stderr, "client: %v\n", err)
		os.Exit(2)
	}

	// One transport for the whole run, built once with a swapping trampoline so a
	// rotated view can repoint the inbound handler without tearing down the
	// listener. The nodes dial this client back by its id, so the listener must
	// outlive every re-emission.
	swap := &handlerSwap{}
	tr, err := cluster.NewTCPTransport(clientID, listen, swap.deliver, mat)
	if err != nil {
		fmt.Fprintf(os.Stderr, "client: tcp listen %s: %v\n", listen, err)
		os.Exit(2)
	}
	defer func() { _ = tr.Close() }()
	for _, g := range parsed {
		for _, na := range g {
			tr.AddPeer(na.id, na.addr)
		}
	}

	s := &session{groups: parsed, swap: swap, tr: tr, op: op, emit: emit, describe: describe, tick: tick, deadline: deadline, timing: timing}

	// Under -service-health the client runs a different recovery: one long-lived
	// router with timeout rotation on, ticked so the rotation and peer probe wake,
	// carrying a continuous load. It never returns.
	if serviceHealth {
		s.runReach(count)
	}
	for range count {
		if status := s.run(); status != 0 {
			os.Exit(status)
		}
	}
	os.Exit(0)
}

// session is what the operations of one client process share.
type session struct {
	groups   [][]nodeAddr
	swap     *handlerSwap
	tr       cluster.Transport
	op       string
	emit     func(*naylamp.RouterHost) (uint64, error)
	describe func(naylamp.RouteResult) string
	tick     time.Duration
	deadline time.Duration
	timing   bool

	// kept is the view that answered the last operation, and drop ends its ticks.
	// The next operation asks it first, because it knows who leads.
	kept *naylamp.RouterHost
	drop context.CancelFunc
}

// run runs the operation once, prints its result, and returns the status to exit
// with. It emits, waits for a result, and re-emits on a rotated view every
// reemitInterval until the deadline. All three operations can be repeated: an
// upsert of the same id and vector, a delete, and a read-only search.
func (s *session) run() int {
	// started is the reference for -timing. It is taken before the first view is
	// built, so the reported elapsed covers all that a caller waits for. The first
	// operation of a process waits for its connections too. It is measured in this
	// process, so it does not depend on the hosts' clocks agreeing.
	started := time.Now()
	ctx, cancel := context.WithDeadline(context.Background(), started.Add(s.deadline))
	defer cancel()
	// The requests of an operation have ids that no other operation has. In the one
	// before, some other view may have used the ids that the kept router comes to
	// next, and an answer to it can still arrive.
	first := firstRequest()
	if s.kept != nil {
		s.kept.NumberFrom(first)
	}
	for gen := 0; gen == 0 || ctx.Err() == nil; gen++ {
		if s.kept == nil {
			if verr := s.look(gen, first); verr != nil {
				fmt.Fprintf(os.Stderr, "client: %v\n", verr)
				return 1
			}
		}
		rh := s.kept
		opID, eerr := s.emit(rh)
		if eerr != nil {
			if errors.Is(eerr, naylamp.ErrInvalidArgument) {
				fmt.Fprintln(os.Stderr, "client: invalid argument")
				return 1
			}
			fmt.Fprintf(os.Stderr, "client: emit: %v\n", eerr)
			return 1
		}

		// Wait for a result for at most one re-emission window, and never past the
		// overall deadline.
		window, done := context.WithTimeout(ctx, reemitInterval)
		res, ok := rh.Wait(window, opID)
		done()
		if perr := rh.Err(); perr != nil {
			fmt.Fprintf(os.Stderr, "client: router host poisoned: %v\n", perr)
			return 1
		}
		if ok && !res.Exhausted {
			switch res.Status {
			case naylamp.StatusOK:
				fmt.Println(s.describe(res))
				s.printTiming("ok", started, gen)
				return 0
			case naylamp.StatusInvalidArgument:
				// A terminal input error: re-emitting cannot change it.
				fmt.Fprintln(os.Stderr, "client: status invalid-argument")
				return 1
			}
		}
		// No result yet, a retryable status, or the router exhausted its own
		// per-view retries: rotate the view and re-emit while the deadline allows.
		// The old router host is abandoned without Close, which would close the
		// shared transport. Every view of an operation numbers its requests from
		// the same one, so a late reply to an old view is either dropped or taken
		// by this one. Both are right, because they carry the same operation.
		s.drop()
		s.kept = nil
	}
	fmt.Fprintf(os.Stderr, "client: no result within %s; the cluster may be unreachable or without a leader\n", s.deadline)
	s.printTiming("timeout", started, 0)
	return 1
}

// printTiming writes one timing line to stdout when -timing is on, and nothing
// at all when it is off, so an ordinary run stays byte-identical. The line is
// key=value in the same shape as the result lines above, so a gate script can
// select it with a prefix match and sum the field it wants. A timed-out
// operation is reported too: a latency run that silently dropped its failures
// would report the mean of the survivors and call it the mean.
// attempts is how many views the operation took, so a slow sample can be told
// apart from one that merely waited out a re-emission window. What a view does by
// itself, like following a hint or asking again during an election, is in the same
// attempt. It is reported as zero when the deadline elapsed with no result.
func (s *session) printTiming(status string, started time.Time, gen int) {
	if !s.timing {
		return
	}
	attempts := 0
	if status == "ok" {
		attempts = gen + 1
	}
	fmt.Printf("timing op=%s status=%s elapsed_us=%d attempts=%d\n",
		s.op, status, time.Since(started).Microseconds(), attempts)
}

// runReach drives the service-health load and exits. It keeps one router
// host alive for the whole run with timeout rotation on, advances that host's
// logical clock from a ticker at the node tick cadence so the rotation and the
// paced peer probe wake, and re-issues the operation up to count times within the
// deadline. A single operation cannot unseat a mute leader: it retires exhausted
// after its bounded per-view retries, before the leader's multi-window step-down
// completes, so the load issues a fresh operation the moment the last one
// exhausts, exactly as the router host contract expects of a caller past a
// budget. It prints the first success and a final tally, and exits 0 if any
// operation was served StatusOK, the recovery observed end to end, or 1 if the
// deadline elapsed with none served. It does not stop at the first success, so
// the same run also sustains the healthy-load control, where every operation is
// served and the leader must never step down.
func (s *session) runReach(count int) {
	// One rotating router host for the whole run. Generation 0 is the identity view,
	// because the router's own timeout rotation, not a rebuilt view, moves the target
	// here; the view is rebuilt only in run.
	rh, verr := s.view(0, firstRequest(), true)
	if verr != nil {
		fmt.Fprintf(os.Stderr, "client: %v\n", verr)
		os.Exit(1)
	}

	ctx, cancel := context.WithTimeout(context.Background(), s.deadline)
	var wg sync.WaitGroup
	wg.Go(func() { tickRouter(ctx, rh, s.tick) })
	halt := func() {
		cancel()
		wg.Wait()
	}

	served, attempted := 0, 0
	for i := 0; i < count && ctx.Err() == nil; i++ {
		attempted++
		opID, eerr := s.emit(rh)
		if eerr != nil {
			if errors.Is(eerr, naylamp.ErrInvalidArgument) {
				fmt.Fprintln(os.Stderr, "client: invalid argument")
				halt()
				os.Exit(1)
			}
			fmt.Fprintf(os.Stderr, "client: emit: %v\n", eerr)
			halt()
			os.Exit(1)
		}
		// Wait for this operation to reach a terminal or exhausted result, never past
		// the overall deadline, then let the next iteration re-issue a fresh one.
		res, ok := rh.Wait(ctx, opID)
		if perr := rh.Err(); perr != nil {
			fmt.Fprintf(os.Stderr, "client: router host poisoned: %v\n", perr)
			halt()
			os.Exit(1)
		}
		switch {
		case ok && !res.Exhausted && res.Status == naylamp.StatusOK:
			served++
			// The first success is the recovery; print it once so the log carries the
			// moment and the committed index, then keep the load going.
			if served == 1 {
				fmt.Printf("service-health: first served at op %d %s\n", i, s.describe(res))
			}
		case ok && !res.Exhausted && res.Status == naylamp.StatusInvalidArgument:
			// A terminal input error: re-issuing cannot change it.
			fmt.Fprintln(os.Stderr, "client: status invalid-argument")
			halt()
			os.Exit(1)
		default:
			// Exhausted its per-view retries, or no result before the deadline: the
			// next iteration issues a fresh operation. Left unprinted so a long run
			// does not flood the log with one line per unserved attempt.
		}
	}
	halt()
	fmt.Printf("service-health load: served=%d attempted=%d\n", served, attempted)
	if served > 0 {
		os.Exit(0)
	}
	os.Exit(1)
}

// look takes a new view for run, and ticks it until it is dropped.
func (s *session) look(gen int, first uint64) error {
	rh, err := s.view(gen, first, false)
	if err != nil {
		return err
	}
	ctx, drop := context.WithCancel(context.Background())
	s.kept, s.drop = rh, drop
	go tickRouter(ctx, rh, s.tick)
	return nil
}

// tickRouter advances the logical clock of a router until ctx ends, from the tick
// after the one that view gave it. When its host is poisoned it stops, and rh.Err
// has the reason.
func tickRouter(ctx context.Context, rh *naylamp.RouterHost, every time.Duration) {
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for now := cluster.Tick(2); ; now++ {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if rh.Tick(now) != nil {
				return
			}
		}
	}
}

// handlerSwap is the client transport's inbound trampoline. The transport is
// built once with swap.deliver, and each rotated view repoints swap at that
// view's router host handler. Because the listener is never recreated, the links
// the nodes cache toward this client survive every re-emission.
type handlerSwap struct {
	mu sync.Mutex
	h  cluster.Handler
}

func (s *handlerSwap) Set(h cluster.Handler) {
	s.mu.Lock()
	s.h = h
	s.mu.Unlock()
}

func (s *handlerSwap) deliver(from cluster.NodeID, data []byte) {
	s.mu.Lock()
	h := s.h
	s.mu.Unlock()
	if h != nil {
		h(from, data)
	}
}

// firstRequest returns the request id that an operation begins at. The operations
// of a process, and the clients that run one after another, have the same id and
// the same address, so a late response to the one before can reach this one, and
// it must not carry the id of a request of this one. It is below half of the
// range, so there is room to count up from it.
func firstRequest() uint64 {
	var b [8]byte
	_, _ = rand.Read(b[:]) // it always fills b
	return binary.LittleEndian.Uint64(b[:]) >> 1
}

// view builds the router host for one re-emission generation: each shard's
// nodes rotated gen positions, so a fresh emission tries a different member
// first, over the shared transport, with the trampoline pointed at the new
// handler. When rotate is false the router has no timeout rotation, because run
// takes another view instead. When it is true, the router rotates its target on a
// timeout and suppresses hints, with the default tunings, so a ticked host
// recovers from a mute leader. first is the request id that the router begins at.
//
// The clock of the router has begun when this returns. Until its first tick a
// router does not wait between two attempts, and it would spend them all at once
// on a group that is electing a leader.
func (s *session) view(gen int, first uint64, rotate bool) (*naylamp.RouterHost, error) {
	shardGroups := make([]cluster.Config, len(s.groups))
	for i, g := range s.groups {
		rotated := rotateNodes(g, gen)
		nodes := make([]cluster.NodeAddr, len(rotated))
		for j, na := range rotated {
			// Addr stays empty because the transport routes by its own peer table.
			nodes[j] = cluster.NodeAddr{ID: na.id}
		}
		shardGroups[i] = cluster.Config{Nodes: nodes}
	}
	router, err := naylamp.NewRouterWithOptions(clientID, cluster.ShardMap{Groups: shardGroups}, naylamp.RouterOptions{FirstRequest: first, RotateOnTimeout: rotate})
	if err != nil {
		return nil, fmt.Errorf("build router: %w", err)
	}
	rh, err := naylamp.NewRouterHost(router, func(h cluster.Handler) cluster.Transport {
		s.swap.Set(h)
		return s.tr
	})
	if err != nil {
		return nil, err
	}
	return rh, rh.Tick(1)
}

// rotateNodes returns a copy of g shifted gen positions, leaving g untouched.
func rotateNodes(g []nodeAddr, gen int) []nodeAddr {
	n := len(g)
	out := make([]nodeAddr, n)
	shift := gen % n
	for i := range n {
		out[i] = g[(i+shift)%n]
	}
	return out
}

// buildOp validates -op and its arguments and returns the closure that emits it
// plus the formatter for its OK result. A validation failure is a usage error.
func buildOp(op string, id uint64, vecArg string, k, dim int) (func(*naylamp.RouterHost) (uint64, error), func(naylamp.RouteResult) string, error) {
	switch op {
	case "put":
		if id == 0 {
			return nil, nil, errors.New("put requires -id (a nonzero vector id)")
		}
		vec, err := parseVecDim(vecArg, dim)
		if err != nil {
			return nil, nil, fmt.Errorf("put: %w", err)
		}
		return func(rh *naylamp.RouterHost) (uint64, error) { return rh.Upsert(id, vec) }, describeWrite, nil
	case "del":
		if id == 0 {
			return nil, nil, errors.New("del requires -id (a nonzero vector id)")
		}
		return func(rh *naylamp.RouterHost) (uint64, error) { return rh.Delete(id) }, describeWrite, nil
	case "search":
		if k <= 0 {
			return nil, nil, errors.New("search requires -k greater than zero")
		}
		vec, err := parseVecDim(vecArg, dim)
		if err != nil {
			return nil, nil, fmt.Errorf("search: %w", err)
		}
		return func(rh *naylamp.RouterHost) (uint64, error) { return rh.Search(vec, k) }, describeSearch, nil
	default:
		return nil, nil, fmt.Errorf("unknown -op %q (want put, del, or search)", op)
	}
}

// describeWrite formats an OK put or delete: a single line carrying the commit
// index, parseable as ok index=N.
func describeWrite(res naylamp.RouteResult) string {
	return fmt.Sprintf("ok index=%d", res.Index)
}

// describeSearch formats an OK search: one line per neighbor as id=N dist=D, in
// rank order, or a single ok neighbors=0 line when the query found nothing.
func describeSearch(res naylamp.RouteResult) string {
	if len(res.Neighbors) == 0 {
		return "ok neighbors=0"
	}
	lines := make([]string, len(res.Neighbors))
	for i, nb := range res.Neighbors {
		lines[i] = fmt.Sprintf("id=%d dist=%g", nb.ID, nb.Distance)
	}
	return strings.Join(lines, "\n")
}

// parseVecDim parses a comma-separated float vector and checks its dimension.
func parseVecDim(s string, dim int) ([]float32, error) {
	if s == "" {
		return nil, errors.New("a -vec is required")
	}
	vec, err := parseVec(s)
	if err != nil {
		return nil, fmt.Errorf("bad vector %q: %w", s, err)
	}
	if len(vec) != dim {
		return nil, fmt.Errorf("vector has dim %d, want %d", len(vec), dim)
	}
	return vec, nil
}

// parseVec parses a comma-separated float32 vector.
func parseVec(s string) ([]float32, error) {
	parts := strings.Split(s, ",")
	vec := make([]float32, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		v, err := strconv.ParseFloat(p, 32)
		if err != nil {
			return nil, fmt.Errorf("component %q: %w", p, err)
		}
		vec = append(vec, float32(v))
	}
	return vec, nil
}
