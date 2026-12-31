package main

import (
	"flag"
	"fmt"
	"log"
	"math/rand/v2"
	"os"
	"os/signal"
	"slices"
	"sync"
	"syscall"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
	"naylamp/engine/naylamp"
	"naylamp/engine/raft"
)

// runNode runs one replica of a shard group over a real TCP transport secured
// with mutual TLS, driven by a wall-clock ticker, until a signal stops it. The
// TLS material comes from the environment; everything else is a flag. The data
// directory is required with no default, so a deployment never silently writes
// state under a temporary path it did not choose.
func runNode(args []string) {
	fs := flag.NewFlagSet("node", flag.ExitOnError)
	var id uint
	var listen, peers, clientSpec, dir string
	var dim int
	var tick time.Duration
	var serviceHealth bool
	var serviceHealthWindows int
	fs.UintVar(&id, "id", 0, "this node's id (required)")
	fs.StringVar(&listen, "listen", "", "listen address host:port (required)")
	fs.StringVar(&peers, "peers", "", "other group members as id=addr,id=addr")
	fs.StringVar(&clientSpec, "client", "", "client as id=addr (empty for none)")
	fs.StringVar(&dir, "dir", "", "data directory (required)")
	fs.IntVar(&dim, "dim", 3, "vector dimension")
	fs.DurationVar(&tick, "tick", 10*time.Millisecond, "logical tick period")
	fs.BoolVar(&serviceHealth, "service-health", false, "as the leader, step down when clients say that they do not hear this node and that they hear a peer; off by default, one feature with the client -service-health, so give it to every node and every client of the group, or to none")
	fs.IntVar(&serviceHealthWindows, "service-health-windows", 0, "for how many election timeouts clients go on saying so before it steps down; 0 is the default, 2")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: naylampd node [flags]")
		fs.PrintDefaults()
		fmt.Fprintln(os.Stderr, "TLS material is read from NAYLAMP_TLS_CERT, NAYLAMP_TLS_KEY, and NAYLAMP_TLS_CA")
	}
	_ = fs.Parse(args)

	if id == 0 || listen == "" || dir == "" {
		fmt.Fprintln(os.Stderr, "node: -id, -listen, and -dir are required")
		fs.Usage()
		os.Exit(2)
	}

	mat, err := tlsMaterialFromEnv()
	if err != nil {
		fmt.Fprintf(os.Stderr, "node: %v\n", err)
		os.Exit(2)
	}

	nid := cluster.NodeID(id)
	// Microsecond stamps, not the standard second resolution: a failover on real
	// hardware completes well inside one second, so a second-resolution log
	// cannot time it. The extra digits sit inside the timestamp field, ahead of
	// the message, so anything reading the message is unaffected.
	logger := log.New(os.Stderr, fmt.Sprintf("node %d: ", id), log.LstdFlags|log.Lmicroseconds)
	logger.Print(version())

	if merr := faultio.MakeDir(faultio.OSOpener, dir, 0o750); merr != nil {
		logger.Fatalf("mkdir %s: %v", dir, merr)
	}

	peerList, err := parseNodeList(peers)
	if err != nil {
		logger.Fatalf("bad -peers: %v", err)
	}

	// Config carries self and peers with ids ascending. The transport does not
	// read Config, so the address stays empty here; peers are dialed through the
	// transport's own peer table registered below.
	memberIDs := []cluster.NodeID{nid}
	for _, p := range peerList {
		memberIDs = append(memberIDs, p.id)
	}
	slices.Sort(memberIDs)
	members := make([]cluster.NodeAddr, len(memberIDs))
	for i, mid := range memberIDs {
		members[i] = cluster.NodeAddr{ID: mid}
	}
	cfg := cluster.Config{Nodes: members}

	// A seed unique per process: the id fixes one coordinate and the wall clock
	// the other, so two nodes never draw the same randomized election timeout.
	rng := rand.New(rand.NewPCG(uint64(id), uint64(time.Now().UnixNano()))) //nolint:gosec // a node seed for randomized election timeouts, not cryptographic
	// The service-health flags turn on the step-down of a leader that clients do
	// not hear while they hear a peer. They are off by default.
	node, err := naylamp.OpenNode(dir, nid, cfg, dim, rng, naylamp.NodeOptions{
		ServiceHealth:        serviceHealth,
		ServiceHealthWindows: serviceHealthWindows,
		ApplyLater:           true,
	})
	if err != nil {
		logger.Fatalf("open node: %v", err)
	}

	var transport *cluster.TCPTransport
	host, err := naylamp.NewHost(node, func(h cluster.Handler) cluster.Transport {
		tr, terr := cluster.NewTCPTransport(nid, listen, h, mat)
		if terr != nil {
			logger.Fatalf("tcp listen %s: %v", listen, terr)
		}
		transport = tr
		return tr
	})
	if err != nil {
		logger.Fatalf("open host: %v", err)
	}

	// A frame that cannot be sent is lost without an error, which the protocol
	// expects. Without these lines the log of a node with a wrong address, a
	// closed port or an expired certificate would only show that it finds no
	// leader.
	transport.WatchLinks(cluster.Links{
		Down: func(peer cluster.NodeID, addr string, err error) {
			logger.Printf("cannot reach node %d at %s: %v", peer, addr, err)
		},
		Up: func(peer cluster.NodeID, addr string, away time.Duration) {
			logger.Printf("reached node %d at %s after %s", peer, addr, away.Round(time.Millisecond))
		},
		Refused: func(from string, err error, n int) {
			logger.Printf("refused a connection from %s, %d since the last of these lines: %v", from, n, err)
		},
		Deaf: func(err error) {
			logger.Printf("cannot take any connection for now: %v", err)
		},
	})
	for _, p := range peerList {
		transport.AddPeer(p.id, p.addr)
	}
	if clientSpec != "" {
		cl, cerr := parseNodeList(clientSpec)
		if cerr != nil || len(cl) != 1 {
			logger.Fatalf("bad -client %q", clientSpec)
		}
		// Without this the node cannot dial the client back and every response
		// is lost in silence.
		transport.AddPeer(cl[0].id, cl[0].addr)
	}

	logger.Printf("listening on %s, group of %d, dir %s", listen, len(members), dir)

	// One ticker goroutine advances the logical clock and reports role changes
	// to stderr, which is how an operator sees who to kill and how a test sees
	// that a leader has emerged.
	stop := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(2)
	// Another goroutine applies what the group commits.
	go func() {
		defer wg.Done()
		if aerr := host.ApplyUntil(stop); aerr != nil {
			logger.Fatalf("apply: %v", aerr)
		}
	}()
	go func() {
		defer wg.Done()
		ticker := time.NewTicker(tick)
		defer ticker.Stop()
		// One read for all three fields. Sampling role, leader and term with
		// separate accessors would take the mutex once each and a delivery could
		// move the replica between them, so the line could report a combination
		// that never held at once. The term is what makes a log auditable for
		// election safety after the fact: two nodes reporting leader in the same
		// term is a violation regardless of how the hosts' clocks compare.
		last := host.Consensus()
		logger.Printf("role=%v leader=%v term=%d", last.Role, last.Leader, last.Term)
		var lastReadCtx uint64
		var refused uint64
		var saidRefused time.Time
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				if terr := host.Tick(); terr != nil {
					// A Host poison is fatal to the process: the node's state is
					// corrupt or its storage is broken.
					logger.Fatalf("tick: %v", terr)
				}
				// The line fires on a role or leader change, and deliberately not
				// on a term that advances by itself. Comparing the term too would
				// add lines on followers and candidates, which take a new term
				// without either field moving, and that would quietly change what
				// a count of these lines means to a reader that already treats
				// such a count as evidence of a role transition. Nothing is lost
				// by leaving it out: a node takes office only by campaigning, and
				// campaigning moves the role first, so every acquisition of
				// leadership still prints the term it was won at, which is what an
				// after-the-fact audit needs.
				// The line of a node that leads no more says why.
				if cur := host.Consensus(); cur.Role != last.Role || cur.Leader != last.Leader {
					why := ""
					if last.Role == raft.RoleLeader {
						why = fmt.Sprintf(" lost=%v", cur.Lost)
					}
					last = cur
					logger.Printf("role=%v leader=%v term=%d%s", cur.Role, cur.Leader, cur.Term, why)
				}
				// A read index confirms only after a majority answered its round,
				// so this line, logged when the context rises, is the observable
				// proof that the majority round completed before any answer. It
				// sits outside the role change above on purpose: a read confirms
				// under steady leadership, which never changes the role line.
				if ctx, idx := host.LastConfirmedRead(); ctx > lastReadCtx {
					lastReadCtx = ctx
					logger.Printf("readindex ctx=%d index=%d", ctx, idx)
				}
				// Once a minute at most, because it is another process that
				// decides how many there are.
				if r := host.Refused(); r.N > refused && time.Since(saidRefused) >= time.Minute {
					logger.Printf("refused a frame of node %d, %d in all since the last of these lines: %v", r.From, r.N-refused, r.Why)
					refused, saidRefused = r.N, time.Now()
				}
			}
		}
	}()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	logger.Printf("shutting down")
	close(stop)
	wg.Wait()
	if cerr := host.Close(); cerr != nil {
		logger.Printf("close: %v", cerr)
	}
	logger.Printf("stopped")
	os.Exit(0)
}
