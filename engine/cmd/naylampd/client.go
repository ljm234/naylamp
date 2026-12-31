package main

import (
	"cmp"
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
	var k, dim, count, parallel int
	var deadline, every, tick time.Duration
	var serviceHealth, timing bool
	fs.StringVar(&listen, "listen", "", "this client's own listen address host:port (required)")
	fs.Var(&groups, "group", "one shard as id=addr,id=addr (repeatable, at least one required)")
	fs.StringVar(&op, "op", "", "operation: put, del, or search (required)")
	fs.Uint64Var(&id, "id", 0, "vector id for put and del")
	fs.StringVar(&vecArg, "vec", "", "vector as f,f,f for put and search")
	fs.IntVar(&k, "k", 10, "number of neighbors to return for search")
	fs.IntVar(&dim, "dim", 3, "vector dimension")
	fs.DurationVar(&deadline, "deadline", 5*time.Second, "deadline for the operation's result")
	fs.BoolVar(&serviceHealth, "service-health", false, "drive a continuous ticked load over one router, which asks the nodes who leads when the leader does not answer; off by default, one feature with the node -service-health, so give it to every node and every client of the group, or to none")
	fs.BoolVar(&timing, "timing", false, "print one timing line per operation to stdout, after the result; off by default, and off means byte-identical output")
	fs.IntVar(&count, "count", 1, "how many times to run the operation, one after another, each with its own deadline, up to the first that fails; under -service-health, how many the load issues within the deadline")
	fs.DurationVar(&every, "every", 0, "with -count, the least time between the starts of two operations, so that a load does not depend on how fast the disks are; 0 is none")
	fs.IntVar(&parallel, "parallel", 1, "under -service-health, how many callers the load has at the same time, each with its own -count and -every; they begin spread over one -every")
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
	if every < 0 {
		fmt.Fprintln(os.Stderr, "client: -every must not be negative")
		os.Exit(2)
	}
	if parallel < 1 {
		fmt.Fprintln(os.Stderr, "client: -parallel must be at least 1")
		os.Exit(2)
	}

	// A flag that is silently ignored is worse than one that is rejected. The load
	// of -service-health has its own reporting and does not time individual
	// operations, and it is the only one with several callers.
	if parallel > 1 && !serviceHealth {
		fmt.Fprintln(os.Stderr, "client: -parallel applies only under -service-health")
		os.Exit(2)
	}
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
	// router with the signal on, ticked so that it asks who leads when it has to,
	// carrying a continuous load. It never returns.
	if serviceHealth {
		s.runReach(parallel, count, every)
	}
	next := pace(every)
	for range count {
		next(context.Background())
		if status := s.run(); status != 0 {
			os.Exit(status)
		}
	}
	os.Exit(0)
}

// pace returns a function that waits until the next operation may start: every
// after the one before it did. One that takes longer delays the next, and the
// ones after it do not start closer together to make up for it. The function
// returns false when ctx is over.
func pace(every time.Duration) func(ctx context.Context) bool {
	var last time.Time
	return func(ctx context.Context) bool {
		more := sleep(ctx, time.Until(last.Add(every)))
		last = time.Now()
		return more
	}
}

// sleep waits for d, or until ctx is over, and returns false when it is.
func sleep(ctx context.Context, d time.Duration) bool {
	if d > 0 {
		select {
		case <-ctx.Done():
		case <-time.After(d):
		}
	}
	return ctx.Err() == nil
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

// runReach drives the service-health load and exits. It keeps one router host
// alive for the whole run with the signal on, advances that host's logical
// clock from a ticker at the node tick cadence so that it asks who leads when
// it has to, and has that many callers over it, which begin spread over one
// every. Each of them issues the operation up to count times within the
// deadline, at that pace. An operation can exhaust its attempts while a mute
// leader steps down and another is elected, so its caller issues a fresh one
// then, exactly as the router host contract expects of a caller past a budget.
// It prints the first success, with the milliseconds that it took, and a final
// tally, and exits 0 if every caller was served StatusOK, the recovery observed
// end to end, or 1 if the deadline elapsed and one never was. It does not stop
// at the first success, so the same run also sustains the healthy-load control,
// where every operation is served and the leader must never step down.
func (s *session) runReach(callers, count int, every time.Duration) {
	// One router host for the whole run. Generation 0 is the identity view,
	// because here the router finds the leader by itself; the view is rebuilt only
	// in run.
	rh, err := s.view(0, firstRequest(), true)
	if err != nil {
		fmt.Fprintf(os.Stderr, "client: %v\n", err)
		os.Exit(1)
	}

	ctx, cancel := context.WithTimeout(context.Background(), s.deadline)
	var clock, all sync.WaitGroup
	clock.Go(func() { tickRouter(ctx, rh, s.tick) })

	var mu sync.Mutex // over the tally and the first error that asking again cannot mend
	var broken error
	served, attempted, leftOut, began := 0, 0, callers, time.Now()
	for k := range callers {
		all.Go(func() {
			sleep(ctx, every*time.Duration(k)/time.Duration(callers))
			next, mine := pace(every), 0
			for i := 0; i < count && next(ctx); i++ {
				res, ok, err := s.issue(ctx, rh)
				mu.Lock()
				attempted++
				if ok {
					served++
					mine++
					// The first success is the recovery; print it once so the log carries the
					// moment and the committed index, then keep the load going.
					if served == 1 {
						fmt.Printf("service-health first: after_ms=%d op=%d %s\n", time.Since(began).Milliseconds(), i, s.describe(res))
					}
					if mine == 1 {
						leftOut--
					}
				}
				if err != nil {
					broken = cmp.Or(broken, err)
					cancel()
				}
				mu.Unlock()
			}
		})
	}
	all.Wait()
	cancel()
	clock.Wait()
	if broken != nil {
		fmt.Fprintf(os.Stderr, "client: %v\n", broken)
		os.Exit(1)
	}
	fmt.Printf("service-health load: served=%d attempted=%d left_out=%d\n", served, attempted, leftOut)
	if leftOut > 0 {
		os.Exit(1)
	}
	os.Exit(0)
}

// issue runs the operation once over a router host, until it ends or ctx does,
// and reports whether it was served. One that is not is asked again, unless
// there is an error.
func (s *session) issue(ctx context.Context, rh *naylamp.RouterHost) (naylamp.RouteResult, bool, error) {
	opID, err := s.emit(rh)
	if errors.Is(err, naylamp.ErrInvalidArgument) {
		return naylamp.RouteResult{}, false, errors.New("invalid argument")
	}
	if err != nil {
		return naylamp.RouteResult{}, false, fmt.Errorf("emit: %w", err)
	}
	res, ok := rh.Wait(ctx, opID)
	if err := rh.Err(); err != nil {
		return res, false, fmt.Errorf("router host poisoned: %w", err)
	}
	if ok && !res.Exhausted && res.Status == naylamp.StatusInvalidArgument {
		return res, false, errors.New("status invalid-argument")
	}
	return res, ok && !res.Exhausted && res.Status == naylamp.StatusOK, nil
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
// handler. health is whether the router has the service-health signal on, so
// that a ticked host recovers from a mute leader. run takes another view
// instead. first is the request id that the router begins at.
//
// The clock of the router has begun when this returns. Until its first tick a
// router does not wait between two attempts, and it would spend them all at once
// on a group that is electing a leader.
func (s *session) view(gen int, first uint64, health bool) (*naylamp.RouterHost, error) {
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
	router, err := naylamp.NewRouterWithOptions(clientID, cluster.ShardMap{Groups: shardGroups}, naylamp.RouterOptions{FirstRequest: first, ServiceHealth: health})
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
