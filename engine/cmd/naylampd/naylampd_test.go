package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"naylamp/engine/cluster"
	"naylamp/engine/cluster/tlstest"
	"naylamp/engine/naylamp"
)

// commandArgs is the variable in which runCommand passes the arguments of a
// command, one on each line.
const commandArgs = "NAYLAMPD_TEST_COMMAND"

// TestMain runs a command of naylampd instead of the tests when runCommand asks
// for one, so a test can run a command in its own process without a build.
func TestMain(m *testing.M) {
	if args := os.Getenv(commandArgs); args != "" {
		os.Args = append(os.Args[:1], strings.Split(args, "\n")...)
		main()
		return
	}
	lastPort.Store(97 * int64(os.Getpid()))
	os.Exit(m.Run())
}

// runCommand runs a command of naylampd to its end, and returns what it wrote and
// its status.
func runCommand(t *testing.T, args ...string) (string, int) {
	t.Helper()
	cmd := exec.Command(os.Args[0]) //nolint:gosec // this test binary
	cmd.Env = append(os.Environ(), commandArgs+"="+strings.Join(args, "\n"))
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		t.Fatalf("run %v: %v", args, err)
	}
	return string(out), cmd.ProcessState.ExitCode()
}

// TestNaylampd_QuorumOverLoopback starts three naylampd node processes on
// loopback. They authenticate each other with mutual TLS, elect a leader, and
// commit a write that one client process sends and another reads back. It uses
// several processes on purpose: it checks that the real binary loads its TLS
// material from the environment, dials peers by certificate identity, and forms
// a quorum.
//
// Under -race the children have the detector too, and the first race that one
// of them finds ends it: see buildNaylampd.
func TestNaylampd_QuorumOverLoopback(t *testing.T) {
	if testing.Short() {
		t.Skip("multi-process integration test: builds and spawns naylampd, skipped under -short")
	}

	bin := buildNaylampd(t)

	// One CA issues certificates for the three nodes and the client, each with
	// its node id as the common name, written to disk exactly as a deployment
	// would provision them. The material is generated straight through tlstest,
	// not by shelling out to the demo's gencerts, so the test owns its inputs.
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("new ca: %v", err)
	}
	certDir := t.TempDir()
	if werr := ca.WritePEM(certDir, 1, 2, 3, uint64(clientID)); werr != nil {
		t.Fatalf("write certs: %v", werr)
	}
	tlsEnv := func(id uint64) []string {
		return append(os.Environ(),
			"NAYLAMP_TLS_CERT="+filepath.Join(certDir, fmt.Sprintf("node-%d.pem", id)),
			"NAYLAMP_TLS_KEY="+filepath.Join(certDir, fmt.Sprintf("node-%d-key.pem", id)),
			"NAYLAMP_TLS_CA="+filepath.Join(certDir, "ca.pem"),
		)
	}

	// Four loopback ports, for three nodes and the client. They are chosen here,
	// because each process has to know the ones of the others when it starts.
	nodeAddrs := []string{freePort(t), freePort(t), freePort(t)}
	clientAddr := freePort(t)

	dataDir := t.TempDir()
	nodeIDs := []uint64{1, 2, 3}
	bufs := make([]*safeBuf, len(nodeIDs))
	cmds := make([]*exec.Cmd, len(nodeIDs))
	for i, id := range nodeIDs {
		peers := make([]string, 0, len(nodeIDs)-1)
		for j, other := range nodeIDs {
			if other == id {
				continue
			}
			peers = append(peers, fmt.Sprintf("%d=%s", other, nodeAddrs[j]))
		}
		buf := &safeBuf{}
		cmd := exec.Command(bin, "node", //nolint:gosec // bin is the binary under test built into a temp dir; every arg is test-controlled
			"-id", strconv.FormatUint(id, 10),
			"-listen", nodeAddrs[i],
			"-peers", strings.Join(peers, ","),
			"-client", fmt.Sprintf("%d=%s", clientID, clientAddr),
			"-dir", filepath.Join(dataDir, fmt.Sprintf("n%d", id)),
			"-tick", "5ms",
		)
		cmd.Env = tlsEnv(id)
		cmd.Stderr = buf
		if serr := cmd.Start(); serr != nil {
			t.Fatalf("start node %d: %v", id, serr)
		}
		bufs[i] = buf
		cmds[i] = cmd
	}

	t.Cleanup(func() {
		stopAll(cmds)
		if t.Failed() {
			for i, b := range bufs {
				t.Logf("--- node %d stderr ---\n%s", nodeIDs[i], b.String())
			}
		}
	})

	// Best-effort readiness: wait for any node to report a nonzero leader before
	// driving the client. If it never appears the client still runs with its own
	// generous deadline and a failure dumps every node's stderr for diagnosis.
	if !waitForLeader(bufs, 15*time.Second) {
		t.Logf("no leader reported within the readiness window; running the client anyway")
	}

	group := fmt.Sprintf("1=%s,2=%s,3=%s", nodeAddrs[0], nodeAddrs[1], nodeAddrs[2])
	const vecArg = "1,0,0"
	const vecID = "7"

	// Put a known vector: read-your-writes starts with a committed write, which
	// demands a leader and a majority to replicate it.
	putOut, putErr, perr := runNaylampdClient(t, bin, tlsEnv(uint64(clientID)),
		"-listen", clientAddr, "-group", group, "-op", "put", "-id", vecID, "-vec", vecArg, "-deadline", "20s")
	if perr != nil {
		t.Fatalf("client put failed (exit error %v)\nstdout: %s\nstderr: %s", perr, putOut, putErr)
	}
	if !strings.HasPrefix(putOut, "ok index=") {
		t.Fatalf("client put stdout was %q, want an ok index= line", putOut)
	}

	// Search the same vector: an OK result that names the written id proves the
	// write was committed to a majority and is served back, which is quorum
	// observed end to end across processes.
	searchOut, searchErr, serr := runNaylampdClient(t, bin, tlsEnv(uint64(clientID)),
		"-listen", clientAddr, "-group", group, "-op", "search", "-vec", vecArg, "-k", "3", "-deadline", "20s")
	if serr != nil {
		t.Fatalf("client search failed (exit error %v)\nstdout: %s\nstderr: %s", serr, searchOut, searchErr)
	}
	if !strings.Contains(searchOut, "id="+vecID) {
		t.Fatalf("client search stdout was %q, want it to contain id=%s (read-your-writes)", searchOut, vecID)
	}
}

// TestNaylampdClient_ExitStatus checks that the client tells an operation that
// the cluster did not serve from one that was never sent. The gate scripts read
// status 1 as the first, and one of their checks passes on it, so a client that
// could not take its own address must not end with 1. The last case is the
// control: a client that starts, and that nobody answers.
func TestNaylampdClient_ExitStatus(t *testing.T) {
	bin := buildNaylampd(t)
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("new ca: %v", err)
	}
	dir := t.TempDir()
	if werr := ca.WritePEM(dir, uint64(clientID)); werr != nil {
		t.Fatalf("write certs: %v", werr)
	}
	env := append(os.Environ(),
		"NAYLAMP_TLS_CERT="+filepath.Join(dir, fmt.Sprintf("node-%d.pem", clientID)),
		"NAYLAMP_TLS_KEY="+filepath.Join(dir, fmt.Sprintf("node-%d-key.pem", clientID)),
		"NAYLAMP_TLS_CA="+filepath.Join(dir, "ca.pem"))
	taken, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("take a port: %v", err)
	}
	defer func() { _ = taken.Close() }()

	for _, c := range []struct {
		name   string
		args   []string
		status int
		says   string
	}{
		{"address taken", []string{"-listen", taken.Addr().String()}, 2, "client: tcp listen"},
		{"count 0", []string{"-listen", freePort(t), "-count", "0"}, 2, "-count must be at least 1"},
		{"count 0 with service-health", []string{"-listen", freePort(t), "-count", "0", "-service-health"}, 2, "-count must be at least 1"},
		{"no caller", []string{"-listen", freePort(t), "-parallel", "0", "-service-health"}, 2, "-parallel must be at least 1"},
		{"several callers without service-health", []string{"-listen", freePort(t), "-parallel", "2"}, 2, "-parallel applies only under -service-health"},
		{"a pace below 0", []string{"-listen", freePort(t), "-every", "-1ms"}, 2, "-every must not be negative"},
		{"no node answers", []string{"-listen", freePort(t)}, 1, "no result within"},
		{"no node answers the first of two", []string{"-listen", freePort(t), "-count", "2"}, 1, "no result within"},
	} {
		args := append(c.args, "-group", "1="+freePort(t), "-op", "search", "-vec", "1,0,0", "-deadline", "100ms")
		_, stderr, rerr := runNaylampdClient(t, bin, env, args...)
		var exit *exec.ExitError
		if !errors.As(rerr, &exit) || exit.ExitCode() != c.status || !strings.Contains(stderr, c.says) {
			t.Errorf("%s: got %v and %q, want status %d and %q", c.name, rerr, stderr, c.status, c.says)
		}
	}
}

// TestNaylampdClient_RunsAnOperationSeveralTimes checks that each one has its
// result and its time, and that each one is a write of its own.
func TestNaylampdClient_RunsAnOperationSeveralTimes(t *testing.T) {
	clientAddr := freePort(t)
	bin, env, addr, _ := startOneNode(t, clientAddr)
	stdout, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", "1", "-vec", "1,0,0", "-deadline", "20s", "-count", "3", "-timing")
	if err != nil {
		t.Fatalf("the client ends with %v: %s", err, stderr)
	}
	said := regexp.MustCompile(`(?m)^ok index=(\d+)\ntiming op=put status=ok elapsed_us=\d+ attempts=\d+$`).FindAllStringSubmatch(stdout, -1)
	if len(said) != 3 || strings.Count(stdout, "\n") != 5 {
		t.Fatalf("the client says %q, want three results with their times", stdout)
	}
	for k := 1; k < len(said); k++ {
		before, _ := strconv.Atoi(said[k-1][1])
		if got, _ := strconv.Atoi(said[k][1]); got <= before {
			t.Fatalf("a write has index %d after one with %d", got, before)
		}
	}
}

// TestPace has operations of which the third takes longer than the pace. The
// next one starts when it ends, the ones after that keep the pace, and the last
// wait ends with its context.
func TestPace(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const ms = time.Millisecond
		ctx, cancel := context.WithTimeout(t.Context(), 100*ms)
		defer cancel()
		next, began := pace(20*ms), time.Now()
		var at []time.Duration
		for next(ctx) {
			at = append(at, time.Since(began))
			if len(at) == 3 {
				time.Sleep(30 * ms)
			}
		}
		if want := []time.Duration{0, 20 * ms, 40 * ms, 70 * ms, 90 * ms}; !slices.Equal(at, want) || time.Since(began) != 100*ms {
			t.Fatalf("they start at %v and the last wait ends at %v, want %v and 100ms", at, time.Since(began), want)
		}
	})
}

// TestNaylampdClient_KeepsAPace checks -every in the two ways that a client
// runs an operation many times. A node alone answers in much less than the
// pace.
func TestNaylampdClient_KeepsAPace(t *testing.T) {
	clientAddr := freePort(t)
	bin, env, addr, _ := startOneNode(t, clientAddr)
	run := func(args ...string) (string, time.Duration) {
		t.Helper()
		began := time.Now()
		stdout, stderr, err := runNaylampdClient(t, bin, env, append(args, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", "1", "-vec", "1,0,0", "-every", "100ms")...)
		if err != nil {
			t.Fatalf("the client ends with %v: %s", err, stderr)
		}
		return stdout, time.Since(began)
	}
	if out, took := run("-count", "4", "-deadline", "20s"); strings.Count(out, "ok index=") != 4 || took < 300*time.Millisecond {
		t.Errorf("four operations take %v and say %q", took, out)
	}
	out, took := run("-count", "1000", "-deadline", "3s", "-service-health")
	tally := regexp.MustCompile(`^service-health first: after_ms=(\d+) op=0 ok index=\d+\nservice-health load: served=(\d+) attempted=(\d+) left_out=0$`)
	said := tally.FindStringSubmatch(out)
	if said == nil || took < 3*time.Second {
		t.Fatalf("a load of three seconds takes %v and says %q", took, out)
	}
	after, _ := strconv.Atoi(said[1])
	served, _ := strconv.Atoi(said[2])
	attempted, _ := strconv.Atoi(said[3])
	if after >= 3000 || served < 1 || served > attempted || attempted > 30 {
		t.Errorf("a load of three seconds, with a pace of ten in each, says %q", out)
	}

	// Several callers at once, each with a count and a pace of its own. The last
	// one begins most of a pace after the first, and ends that much later.
	out, took = run("-count", "3", "-parallel", "20", "-deadline", "20s", "-service-health")
	if said = tally.FindStringSubmatch(out); said == nil || said[2] != "60" || said[3] != "60" || took < 295*time.Millisecond {
		t.Errorf("twenty callers with three operations each take %v and say %q", took, out)
	}

	// The second of these begins after the deadline, so nobody serves it.
	out, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", "1", "-vec", "1,0,0", "-parallel", "2", "-every", "12s", "-deadline", "3s", "-service-health")
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 1 || !strings.HasSuffix(out, "\nservice-health load: served=1 attempted=1 left_out=1") {
		t.Errorf("a caller that is not served: got %v, %q and %q, want status 1", err, out, stderr)
	}

	// The node refuses a vector of another width. Asking again cannot mend that,
	// so the load does not go on until its deadline.
	began := time.Now()
	_, stderr, err = runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", "1", "-dim", "4", "-vec", "1,0,0,0", "-parallel", "2", "-count", "1000", "-every", "100ms", "-deadline", "60s", "-service-health")
	if !errors.As(err, &exit) || exit.ExitCode() != 1 || stderr != "client: status invalid-argument" || time.Since(began) > 30*time.Second {
		t.Errorf("a load that the node refuses: got %v and %q after %v, want status 1 at once", err, stderr, time.Since(began))
	}
}

// TestNaylampdClient_AsksWhoLeads gives a client a group whose first node does
// not run. With the service-health signal on, its only operation goes from
// there to the second one, which says that it leads.
func TestNaylampdClient_AsksWhoLeads(t *testing.T) {
	clientAddr := freePort(t)
	bin, env, addr, _ := startOneNode(t, clientAddr)
	stdout, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "2="+freePort(t)+",1="+addr, "-op", "put", "-id", "1", "-vec", "1,0,0", "-deadline", "20s", "-service-health")
	if err != nil || !strings.HasSuffix(stdout, "\nservice-health load: served=1 attempted=1 left_out=0") {
		t.Errorf("the client ends with %v and says %q and %q, want that it is served", err, stdout, stderr)
	}
}

// scripted is a transport whose other end is a function. It can be late and it can
// lose what it is given, which is all that a transport promises.
type scripted func(to cluster.NodeID, req naylamp.ClientRequest)

func (s scripted) Send(to cluster.NodeID, data []byte) error {
	env, err := cluster.DecodeMessage(data)
	if err != nil {
		return err
	}
	req, err := naylamp.DecodeClientRequest(env)
	if err != nil {
		return err
	}
	s(to, req)
	return nil
}

func (s scripted) Close() error { return nil }

// printed runs f and returns what it wrote to the standard output.
func printed(t *testing.T, f func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("pipe: %v", err)
	}
	stdout := os.Stdout
	os.Stdout = w
	f()
	os.Stdout = stdout
	_ = w.Close()
	out, err := io.ReadAll(r)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	return string(out)
}

// TestSession_ALateAnswerIsNotOneOfTheNextOperation writes twice over a group that
// node 3 leads. The first write takes three views: node 3 is late to answer the
// first of them, and node 2 says nothing to the second. The third is served, and
// is kept. The second write is lost, and then comes the late answer. The client may
// not take it for one to the second write, which no node has received.
func TestSession_ALateAnswerIsNotOneOfTheNextOperation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		swap := &handlerSwap{}
		answer := func(from cluster.NodeID, resp naylamp.ClientResponse) {
			frame, err := naylamp.EncodeClientResponse(from, clientID, resp)
			if err != nil {
				t.Errorf("encode: %v", err)
				return
			}
			swap.deliver(from, frame)
		}
		var late uint64 // the request that node 3 is late to answer
		second := false
		s := &session{
			groups: [][]nodeAddr{{{id: 1}, {id: 2}, {id: 3}}}, swap: swap,
			tr: scripted(func(to cluster.NodeID, req naylamp.ClientRequest) {
				switch {
				case second:
					answer(3, naylamp.ClientResponse{ReqID: late, Status: naylamp.StatusOK, Index: 10})
				case to == 1:
					answer(1, naylamp.ClientResponse{ReqID: req.ReqID, Status: naylamp.StatusNotLeader, Leader: 3})
				case to == 3 && late == 0:
					late = req.ReqID
				case to == 3:
					answer(3, naylamp.ClientResponse{ReqID: req.ReqID, Status: naylamp.StatusOK, Index: 11})
				}
			}),
			emit:     func(rh *naylamp.RouterHost) (uint64, error) { return rh.Upsert(1, []float32{1, 0, 0}) },
			describe: describeWrite, tick: 10 * time.Millisecond, deadline: 2 * time.Second,
		}
		defer func() {
			if s.kept != nil {
				s.drop()
			}
		}()
		status := -1
		if said := printed(t, func() { status = s.run() }); status != 0 || said != "ok index=11\n" || late == 0 {
			t.Fatalf("the first write ends with %d and %q", status, said)
		}
		second = true
		if said := printed(t, func() { status = s.run() }); status != 1 || said != "" {
			t.Fatalf("the second write ends with %d and %q, and no node has it", status, said)
		}
	})
}

// TestNaylampdClient_AsksAGroupWithNoLeaderCalmly runs a client over three members
// that answer at once that nobody leads. Between two elections a real group does
// that, and a client that asked again at once would send thousands of requests.
func TestNaylampdClient_AsksAGroupWithNoLeaderCalmly(t *testing.T) {
	bin := buildNaylampd(t)
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("new ca: %v", err)
	}
	dir := t.TempDir()
	if werr := ca.WritePEM(dir, 1, 2, 3, uint64(clientID)); werr != nil {
		t.Fatalf("write certs: %v", werr)
	}
	pem := func(name string) string { return filepath.Join(dir, name) }
	clientAddr := freePort(t)
	var asked atomic.Int64
	var group []string
	for id := cluster.NodeID(1); id <= 3; id++ {
		mat, lerr := cluster.LoadTLSMaterial(pem(fmt.Sprintf("node-%d.pem", id)), pem(fmt.Sprintf("node-%d-key.pem", id)), pem("ca.pem"))
		if lerr != nil {
			t.Fatalf("load certs: %v", lerr)
		}
		var tr *cluster.TCPTransport
		ready := make(chan struct{})
		tr, err = cluster.NewTCPTransport(id, "127.0.0.1:0", func(from cluster.NodeID, data []byte) {
			<-ready
			env, derr := cluster.DecodeMessage(data)
			if derr != nil {
				return
			}
			req, derr := naylamp.DecodeClientRequest(env)
			if derr != nil {
				return
			}
			asked.Add(1)
			if resp, eerr := naylamp.EncodeClientResponse(id, from, naylamp.ClientResponse{ReqID: req.ReqID, Status: naylamp.StatusNotLeader}); eerr == nil {
				_ = tr.Send(from, resp)
			}
		}, mat)
		if err != nil {
			t.Fatalf("member %d: %v", id, err)
		}
		tr.AddPeer(clientID, clientAddr)
		close(ready)
		t.Cleanup(func() { _ = tr.Close() })
		group = append(group, fmt.Sprintf("%d=%s", id, tr.Addr()))
	}
	env := append(os.Environ(), "NAYLAMP_TLS_CERT="+pem(fmt.Sprintf("node-%d.pem", clientID)), "NAYLAMP_TLS_KEY="+pem(fmt.Sprintf("node-%d-key.pem", clientID)), "NAYLAMP_TLS_CA="+pem("ca.pem"))
	_, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", strings.Join(group, ","), "-op", "put", "-id", "1", "-vec", "1,0,0", "-deadline", "2s")
	if err == nil || !strings.Contains(stderr, "no result within 2s") {
		t.Fatalf("the client ends with %v and %q, want no result", err, stderr)
	}
	if n := asked.Load(); n < 9 || n > 100 {
		t.Fatalf("the client asked %d times in two seconds, want some tens", n)
	}
}

// TestNaylampdClient_LateAnswer runs two clients one after the other at the same
// address, as a script does. The node cannot reach the first one, which ends
// without an answer. The second one sends its write to an address where nobody
// reads, so no node ever sees it, and then the answers to the first arrive. It
// must not say that its write was done.
func TestNaylampdClient_LateAnswer(t *testing.T) {
	clientAddr := freePort(t)
	open := make(chan struct{})
	link, back := relay(t, clientAddr, open)
	bin, env, nodeAddr, _ := startOneNode(t, link)
	put := func(group, id, deadline string) (string, string, error) {
		return runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+group, "-op", "put", "-id", id, "-vec", "1,0,0", "-deadline", deadline)
	}

	stdout, stderr, err := put(nodeAddr, "101", "1s")
	if err == nil || !strings.Contains(stderr, "no result within") {
		t.Fatalf("the first client was answered (%q), so there is no late answer: %q", stdout, stderr)
	}
	nobody, lerr := net.Listen("tcp", "127.0.0.1:0")
	if lerr != nil {
		t.Fatalf("listen where nobody reads: %v", lerr)
	}
	defer func() { _ = nobody.Close() }()
	close(open)
	stdout, stderr, err = put(nobody.Addr().String(), "102", "3s")
	if err == nil {
		t.Fatalf("the client says %q of a write that no node received", stdout)
	}
	if !strings.Contains(stderr, "no result within") {
		t.Fatalf("the second client ended with %v and %q, want no result", err, stderr)
	}
	if back.Load() == 0 {
		t.Fatalf("the node did not reach the second client, so no late answer came")
	}
}

// TestNaylampd_SaysItsCommit builds the daemon in a repository of its own and reads
// the commit back, before and after a change that is not committed.
func TestNaylampd_SaysItsCommit(t *testing.T) {
	tree := t.TempDir()
	git := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", tree, "-c", "user.name=test", "-c", "user.email=test@localhost", "-c", "commit.gpgsign=false"}, args...)...) //nolint:gosec // every arg is test-controlled
		cmd.Env = append(os.Environ(), "GIT_CONFIG_GLOBAL="+os.DevNull, "GIT_CONFIG_NOSYSTEM=1")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	sources, err := filepath.Abs("../..")
	if err != nil {
		t.Fatalf("find the engine: %v", err)
	}
	if cerr := os.CopyFS(tree, os.DirFS(sources)); cerr != nil {
		t.Fatalf("copy the engine: %v", cerr)
	}
	git("init", "-q")
	git("add", "-A")
	git("commit", "-q", "-m", "the tree under test")
	commit := git("rev-parse", "HEAD")

	says := func() string {
		t.Helper()
		bin := filepath.Join(t.TempDir(), "naylampd")
		build := exec.Command("go", "build", "-buildvcs=true", "-o", bin, "./cmd/naylampd") //nolint:gosec // building the package under test with the go toolchain, a fixed command
		build.Dir = tree
		build.Env = append(os.Environ(), "GOWORK=off")
		if out, berr := build.CombinedOutput(); berr != nil {
			t.Fatalf("build naylampd: %v\n%s", berr, out)
		}
		out, verr := exec.Command(bin, "version").Output() //nolint:gosec // bin is the binary under test built into a temp dir
		if verr != nil {
			t.Fatalf("version: %v", verr)
		}
		return string(out)
	}
	if got, want := says(), "naylampd commit "+commit+", go"; !strings.HasPrefix(got, want) {
		t.Fatalf("says %q, want it to begin with %q", got, want)
	}
	if werr := os.WriteFile(filepath.Join(tree, "more.txt"), []byte("more"), 0o600); werr != nil {
		t.Fatalf("change the tree: %v", werr)
	}
	if got, want := says(), "naylampd commit "+commit+" with changes that are not committed, go"; !strings.HasPrefix(got, want) {
		t.Fatalf("says %q, want it to begin with %q", got, want)
	}
}

// pair is a group of two nodes. Each of the two folders of certs has
// certificates for both and for a client, of a CA of its own.
type pair struct {
	bin, dir string
	addrs    map[uint64]string
}

func newPair(t *testing.T) pair {
	t.Helper()
	p := pair{bin: buildNaylampd(t), dir: t.TempDir(), addrs: map[uint64]string{1: freePort(t), 2: freePort(t)}}
	for _, certs := range []string{"ours", "other"} {
		ca, err := tlstest.NewCA()
		if err != nil {
			t.Fatalf("new ca: %v", err)
		}
		if werr := ca.WritePEM(filepath.Join(p.dir, certs), 1, 2, uint64(clientID)); werr != nil {
			t.Fatalf("write certs: %v", werr)
		}
	}
	return p
}

// start starts one of the two, with more flags if there are any, and returns
// its log. It ends with the test.
func (p pair) start(t *testing.T, id uint64, certs string, more ...string) (*exec.Cmd, *safeBuf) {
	t.Helper()
	peer := 3 - id
	args := append([]string{"node", "-id", strconv.FormatUint(id, 10), "-listen", p.addrs[id],
		"-peers", fmt.Sprintf("%d=%s", peer, p.addrs[peer]), "-dir", filepath.Join(p.dir, fmt.Sprintf("data-%d", id))}, more...)
	node := exec.Command(p.bin, args...) //nolint:gosec // bin is the binary under test built into a temp dir; every arg is test-controlled
	node.Env = append(os.Environ(),
		"NAYLAMP_TLS_CERT="+filepath.Join(p.dir, certs, fmt.Sprintf("node-%d.pem", id)),
		"NAYLAMP_TLS_KEY="+filepath.Join(p.dir, certs, fmt.Sprintf("node-%d-key.pem", id)),
		"NAYLAMP_TLS_CA="+filepath.Join(p.dir, certs, "ca.pem"))
	buf := &safeBuf{}
	node.Stderr = buf
	if err := node.Start(); err != nil {
		t.Fatalf("start node %d: %v", id, err)
	}
	t.Cleanup(func() { stopAll([]*exec.Cmd{node}) })
	return node, buf
}

// says waits until the log has that text.
func says(t *testing.T, log *safeBuf, text string) {
	t.Helper()
	for end := time.Now().Add(20 * time.Second); !strings.Contains(log.String(), text); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("the log does not say %q:\n%s", text, log.String())
		}
	}
}

// TestNaylampdNode_SaysWhyItCannotReachAPeer starts a node whose only peer is
// not there. A node with a certificate of another CA then takes the place of
// that peer, and at the end the right one does. The log of the first node has
// to say each of these things once.
func TestNaylampdNode_SaysWhyItCannotReachAPeer(t *testing.T) {
	p := newPair(t)
	_, log := p.start(t, 1, "ours")
	away := "cannot reach node 2 at " + p.addrs[2] + ": "
	says(t, log, away+"connect: connection refused")
	stranger, _ := p.start(t, 2, "other")
	says(t, log, away+"cluster: tls peer certificate not signed by the trusted CA: x509: ")
	says(t, log, "refused a connection from 127.0.0.1, 1 since the last of these lines: remote error: tls: ")
	stopAll([]*exec.Cmd{stranger})
	p.start(t, 2, "ours")
	says(t, log, "reached node 2 at "+p.addrs[2]+" after ")

	if got := strings.Count(log.String(), away+"connect: connection refused"); got != 1 {
		t.Fatalf("one reason is told %d times, want 1:\n%s", got, log.String())
	}
}

// TestNaylampdNode_SaysWhyItLostTheLead ends the node that does not lead. The
// one that leads has no majority then, and its line that it is a follower says
// so. A tick of 50 ms leaves time for a machine that is busy with other tests.
func TestNaylampdNode_SaysWhyItLostTheLead(t *testing.T) {
	p := newPair(t)
	nodes, logs := map[uint64]*exec.Cmd{}, map[uint64]*safeBuf{}
	for id := range p.addrs {
		nodes[id], logs[id] = p.start(t, id, "ours", "-tick", "50ms")
	}
	leader := uint64(0)
	for end := time.Now().Add(20 * time.Second); leader == 0; time.Sleep(20 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("no node leads:\n%s%s", logs[1], logs[2])
		}
		for id, log := range logs {
			if strings.Contains(log.String(), "role=leader") {
				leader = id
			}
		}
	}
	stopAll([]*exec.Cmd{nodes[3-leader]})
	says(t, logs[leader], "lost=")

	roles := regexp.MustCompile("role=.*").FindAllString(logs[leader].String(), -1)
	led, after := roles[len(roles)-2], roles[len(roles)-1]
	term := strings.TrimPrefix(led, fmt.Sprintf("role=leader leader=%d ", leader))
	if term == led || after != "role=follower leader=0 "+term+" lost=quorum" {
		t.Fatalf("the last lines of the node that led are %q and %q", led, after)
	}
}

// TestNaylampdNode_LeavesWhenAClientDoesNotHearIt has a client tell the node
// that does not lead, twenty times a second, that it does not hear the one that
// does. With -service-health that one has to step down for it. It stays without
// that flag, and when -service-health-windows asks for much more.
func TestNaylampdNode_LeavesWhenAClientDoesNotHearIt(t *testing.T) {
	for _, tc := range []struct {
		flags  []string
		leaves bool
	}{
		{[]string{"-service-health"}, true},
		{[]string{"-service-health", "-service-health-windows", "1000"}, false},
		{nil, false},
	} {
		p, logs := newPair(t), map[uint64]*safeBuf{}
		for id := range p.addrs {
			_, logs[id] = p.start(t, id, "ours", append(tc.flags, "-tick", "20ms")...)
		}
		mat, err := cluster.LoadTLSMaterial(filepath.Join(p.dir, "ours", fmt.Sprintf("node-%d.pem", clientID)), filepath.Join(p.dir, "ours", fmt.Sprintf("node-%d-key.pem", clientID)), filepath.Join(p.dir, "ours", "ca.pem"))
		if err != nil {
			t.Fatalf("the certificate of the client: %v", err)
		}
		tr, err := cluster.NewTCPTransport(clientID, "127.0.0.1:0", func(cluster.NodeID, []byte) {}, mat)
		if err != nil {
			t.Fatalf("new transport: %v", err)
		}
		for id, addr := range p.addrs {
			tr.AddPeer(cluster.NodeID(id), addr)
		}
		left, wait := false, 4*time.Second
		if tc.leaves {
			wait = 20 * time.Second
		}
		for end := time.Now().Add(wait); !left && time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
			for id, log := range logs {
				roles := regexp.MustCompile("role=.*").FindAllString(log.String(), -1)
				left = left || strings.Contains(log.String(), "lost=client")
				if len(roles) == 0 || !strings.HasPrefix(roles[len(roles)-1], "role=leader") {
					continue
				}
				frame, err := naylamp.EncodeClientRequest(clientID, cluster.NodeID(3-id), naylamp.ClientRequest{Op: naylamp.ReqLeader, ID: id})
				if err != nil {
					t.Fatalf("encode: %v", err)
				}
				_ = tr.Send(cluster.NodeID(3-id), frame)
			}
		}
		_ = tr.Close()
		if left != tc.leaves {
			t.Errorf("with %q the leader leaves for the client: %t, want %t\n%s\n%s", tc.flags, left, tc.leaves, logs[1], logs[2])
		}
	}
}

// TestNaylampdNode_KeepsFilesForItself opens many more connections than a node may
// have files, and they say nothing and stay. The writes of a client have to be
// answered all the same, and a node with no file left could not save them.
func TestNaylampdNode_KeepsFilesForItself(t *testing.T) {
	clientAddr := freePort(t)
	bin, env, addr, log := startOneNode(t, clientAddr, "ulimit -n 20")
	for range 60 {
		conn, err := net.Dial("tcp", addr)
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		t.Cleanup(func() { _ = conn.Close() })
	}
	for _, id := range []string{"1", "2"} {
		stdout, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", id, "-vec", "1,0,0", "-deadline", "20s")
		if err != nil || !strings.HasPrefix(stdout, "ok index=") {
			t.Fatalf("write %s is not answered: %v, %q and %q\n%s", id, err, stdout, stderr, log.String())
		}
	}
	if said := log.String(); strings.Contains(said, "cannot take any connection") {
		t.Fatalf("the node had no file left:\n%s", said)
	}
}

// startOneNode builds the daemon and starts a node that leads a group of its
// own, with its data and the certificates in a temporary folder. It returns the
// binary, the environment of a client, the address of the node and its log.
// client is where the node sends its answers. before are commands that the shell
// runs in the process of the node before it becomes one.
func startOneNode(t *testing.T, client string, before ...string) (string, []string, string, *safeBuf) {
	t.Helper()
	bin := buildNaylampd(t)
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("new ca: %v", err)
	}
	dir := t.TempDir()
	if werr := ca.WritePEM(dir, 1, uint64(clientID)); werr != nil {
		t.Fatalf("write certs: %v", werr)
	}
	env := func(id uint64) []string {
		return append(os.Environ(),
			"NAYLAMP_TLS_CERT="+filepath.Join(dir, fmt.Sprintf("node-%d.pem", id)),
			"NAYLAMP_TLS_KEY="+filepath.Join(dir, fmt.Sprintf("node-%d-key.pem", id)),
			"NAYLAMP_TLS_CA="+filepath.Join(dir, "ca.pem"))
	}
	addr, buf := freePort(t), &safeBuf{}
	script := strings.Join(append(before, `exec "$0" "$@"`), " && ")
	node := exec.Command("sh", "-c", script, bin, "node", "-id", "1", "-listen", addr, //nolint:gosec // bin is the binary under test built into a temp dir; every arg is test-controlled
		"-client", fmt.Sprintf("%d=%s", clientID, client), "-dir", filepath.Join(dir, "data"))
	node.Env = env(1)
	node.Stderr = buf
	if serr := node.Start(); serr != nil {
		t.Fatalf("start the node: %v", serr)
	}
	t.Cleanup(func() { stopAll([]*exec.Cmd{node}) })
	if !waitForLeader([]*safeBuf{buf}, 15*time.Second) {
		t.Fatalf("the node does not lead its group of one:\n%s", buf.String())
	}
	return bin, env(uint64(clientID)), addr, buf
}

// byteCount is a writer that only counts.
type byteCount struct{ atomic.Int64 }

func (c *byteCount) Write(p []byte) (int, error) {
	c.Add(int64(len(p)))
	return len(p), nil
}

// relay listens on a loopback port and carries what comes in to addr and back,
// once open is closed. Until then it takes the connections and carries nothing.
// It returns its own address, and a count of the bytes that addr sent back.
func relay(t *testing.T, addr string, open <-chan struct{}) (string, *byteCount) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen for a relay: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	back := &byteCount{}
	serve := func(in net.Conn) {
		<-open
		// Whoever is at the other end may still be starting.
		for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
			if out, derr := net.Dial("tcp", addr); derr == nil {
				go func() {
					_, _ = io.Copy(out, in)
					_ = out.Close()
				}()
				_, _ = io.Copy(io.MultiWriter(in, back), out)
				_ = in.Close()
				return
			}
		}
		_ = in.Close()
	}
	go func() {
		for {
			in, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go serve(in)
		}
	}()
	return ln.Addr().String(), back
}

// buildNaylampd builds the daemon and returns the path of the binary. It has
// the race detector when this test has it, and ends at the first race that it
// finds.
func buildNaylampd(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "naylampd")
	args := []string{"build", "-o", bin}
	if info, ok := debug.ReadBuildInfo(); ok && slices.Contains(info.Settings, debug.BuildSetting{Key: "-race", Value: "true"}) {
		args = append(args, "-race")
		t.Setenv("GORACE", "halt_on_error=1")
	}
	if out, err := exec.Command("go", append(args, ".")...).CombinedOutput(); err != nil { //nolint:gosec // building the package under test with the go toolchain, a fixed command
		t.Fatalf("build naylampd: %v\n%s", err, out)
	}
	return bin
}

// runNaylampdClient runs one client invocation to completion and returns its
// stdout, stderr, and the run error (non-nil on a nonzero exit).
func runNaylampdClient(t *testing.T, bin string, env []string, args ...string) (string, string, error) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	cmd := exec.Command(bin, append([]string{"client"}, args...)...) //nolint:gosec // bin is the binary under test built into a temp dir; args are test-controlled
	cmd.Env = env
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return strings.TrimSpace(stdout.String()), strings.TrimSpace(stderr.String()), err
}

// waitForLeader polls the captured node stderr until one reports a nonzero
// leader id (role log line leader=N with N >= 1) or the timeout elapses.
func waitForLeader(bufs []*safeBuf, timeout time.Duration) bool {
	leaderRe := regexp.MustCompile(`leader=[1-9]`)
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		for _, b := range bufs {
			if leaderRe.MatchString(b.String()) {
				return true
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	return false
}

// stopAll signals every node to shut down gracefully, then waits a bounded time
// for each, killing any that does not exit in time.
func stopAll(cmds []*exec.Cmd) {
	for _, c := range cmds {
		if c.Process != nil {
			_ = c.Process.Signal(syscall.SIGTERM)
		}
	}
	for _, c := range cmds {
		done := make(chan struct{})
		go func(c *exec.Cmd) { _ = c.Wait(); close(done) }(c)
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			_ = c.Process.Kill()
			<-done
		}
	}
}

// lastPort is the port that freePort gave last, from the first one. TestMain
// has each run begin at another.
var lastPort atomic.Int64

// freePort returns a loopback address on which nothing listens, for a child to
// bind. Its port is below the ones that a system gives to outgoing connections,
// from 32768 on in Linux and from 49152 on in macOS, so none of them takes it
// before the child does. No port is given twice.
func freePort(t *testing.T) string {
	t.Helper()
	const first, ports = 24000, 8000
	for range 100 {
		addr := fmt.Sprintf("127.0.0.1:%d", first+lastPort.Add(1)%ports)
		ln, err := net.Listen("tcp", addr)
		if err != nil {
			continue // somebody else has it
		}
		if cerr := ln.Close(); cerr != nil {
			t.Fatalf("release port: %v", cerr)
		}
		return addr
	}
	t.Fatal("no port is free")
	return ""
}

// safeBuf is a concurrency-safe byte sink for a child's stderr, written by the
// exec pump goroutine and read by the readiness poll and the failure dump.
type safeBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *safeBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *safeBuf) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// TestParseNodeList reads lists as they are written after -peers and -group. Id 0
// is refused here, because it is the one that means no node.
func TestParseNodeList(t *testing.T) {
	for list, want := range map[string]int{
		"":                                 0,
		"1=a:1":                            1,
		" 1=a:1 , 2=b:2 ,":                 2,
		"0=a:1":                            -1,
		"1=a:1,0=b:2":                      -1,
		"1":                                -1,
		"1=":                               -1,
		"x=a:1":                            -1,
		"-1=a:1":                           -1,
		"18446744073709551616=a:1":         -1,
		"18446744073709551615=[::1]:65535": 1,
	} {
		nodes, err := parseNodeList(list)
		if got := len(nodes); (err != nil) != (want < 0) || err == nil && got != want {
			t.Errorf("%q gives %d nodes and %v, want %d", list, got, err, want)
		}
	}
}

// TestNaylampdNode_GoesOnAfterAFrameThatItCannotRead sends a node one frame that
// makes no sense, with the certificate of the client. The node has to say so, and
// to answer the next client.
func TestNaylampdNode_GoesOnAfterAFrameThatItCannotRead(t *testing.T) {
	clientAddr := freePort(t)
	bin, env, addr, log := startOneNode(t, clientAddr)
	last := func(name string) string {
		for _, v := range slices.Backward(env) {
			if value, ok := strings.CutPrefix(v, name+"="); ok {
				return value
			}
		}
		return ""
	}
	mat, err := cluster.LoadTLSMaterial(last("NAYLAMP_TLS_CERT"), last("NAYLAMP_TLS_KEY"), last("NAYLAMP_TLS_CA"))
	if err != nil {
		t.Fatalf("the certificate of the client: %v", err)
	}
	tr, err := cluster.NewTCPTransport(clientID, "127.0.0.1:0", func(cluster.NodeID, []byte) {}, mat)
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	tr.AddPeer(1, addr)
	if serr := tr.Send(1, []byte("hello")); serr != nil {
		t.Fatalf("send: %v", serr)
	}
	line := fmt.Sprintf("refused a frame of node %d, 1 in all since the last of these lines: cluster: decode message: ", clientID)
	for end := time.Now().Add(20 * time.Second); !strings.Contains(log.String(), line); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("the log does not say %q:\n%s", line, log.String())
		}
	}
	stdout, stderr, err := runNaylampdClient(t, bin, env, "-listen", clientAddr, "-group", "1="+addr, "-op", "put", "-id", "1", "-vec", "1,0,0", "-deadline", "20s")
	if err != nil || !strings.HasPrefix(stdout, "ok index=") {
		t.Fatalf("a client is not answered after that: %v, %q and %q\n%s", err, stdout, stderr, log.String())
	}
}
