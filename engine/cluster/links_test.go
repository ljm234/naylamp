package cluster

import (
	"bytes"
	"context"
	"crypto/tls"
	"fmt"
	"net"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"naylamp/engine/persist"
)

// linkEvents gathers what Links is told, in order.
type linkEvents chan string

func (e linkEvents) links() Links {
	return Links{
		Down: func(peer NodeID, addr string, err error) { e <- fmt.Sprintf("down %d %s: %v", peer, addr, err) },
		Up: func(peer NodeID, addr string, away time.Duration) {
			e <- fmt.Sprintf("up %d %s %t", peer, addr, away > 0)
		},
		Refused: func(from string, err error, n int) { e <- fmt.Sprintf("refused %s %d: %v", from, n, err) },
		Deaf:    func(err error) { e <- fmt.Sprintf("deaf: %v", err) },
	}
}

// next returns the next thing that was told, or fails after a while.
func (e linkEvents) next(t *testing.T) string {
	t.Helper()
	select {
	case s := <-e:
		return s
	case <-time.After(10 * time.Second):
		t.Fatal("nothing was told about the links")
		return ""
	}
}

// quiet fails if something was told that the test has not read.
func (e linkEvents) quiet(t *testing.T) {
	t.Helper()
	select {
	case s := <-e:
		t.Fatalf("told once more: %s", s)
	default:
	}
}

// TestLinks_OneLineForEachReason follows a peer that is away for two reasons,
// one after the other, and then comes back. The node dials it for every frame,
// and each reason is told once.
func TestLinks_OneLineForEachReason(t *testing.T) {
	ca := mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	events := make(linkEvents, 100)
	tr.WatchLinks(events.links())

	// At first, what listens there does not speak TLS.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	addr := ln.Addr().String()
	var dials atomic.Int64
	go func() {
		for {
			conn, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			dials.Add(1)
			_, _ = conn.Write([]byte("HTTP/1.1 400 Bad Request\r\n\r\n"))
			_, _ = conn.Read(make([]byte, 1024))
			_ = conn.Close()
		}
	}()
	tr.AddPeer(2, addr)
	sendUntil := func(what string, done func() bool) {
		t.Helper()
		for end := time.Now().Add(20 * time.Second); !done(); time.Sleep(2 * time.Millisecond) {
			if time.Now().After(end) {
				t.Fatalf("no %s in 20 s", what)
			}
			if serr := tr.Send(2, []byte("frame")); serr != nil {
				t.Fatalf("send: %v", serr)
			}
		}
	}
	sendUntil("five dials", func() bool { return dials.Load() >= 5 })
	if got := events.next(t); !strings.HasPrefix(got, "down 2 "+addr+": tls: ") {
		t.Fatalf("first reason: %s", got)
	}
	events.quiet(t)

	// Then nothing listens there. If a dial was waiting to be accepted when the
	// listener closed, it is reset, and that is a reason of its own.
	_ = ln.Close()
	second := func() string {
		sendUntil("second reason", func() bool { return len(events) > 0 })
		return events.next(t)
	}
	got := second()
	if strings.Contains(got, "reset by peer") || strings.Contains(got, "broken pipe") {
		got = second()
	}
	if !strings.HasPrefix(got, "down 2 "+addr+": ") || !strings.Contains(got, "refused") {
		t.Fatalf("second reason: %s", got)
	}

	// And then the peer is there.
	var arrived atomic.Int64
	peer, err := NewTCPTransport(2, addr, func(NodeID, []byte) { arrived.Add(1) }, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("the peer cannot listen at %s: %v", addr, err)
	}
	defer func() { _ = peer.Close() }()
	sendUntil("frame", func() bool { return arrived.Load() > 0 })
	if got, want := events.next(t), "up 2 "+addr+" true"; got != want {
		t.Fatalf("told %q, want %q", got, want)
	}
	events.quiet(t)
}

// TestLinks_ReasonsThatDifferInNumbers checks which dials count as one reason.
func TestLinks_ReasonsThatDifferInNumbers(t *testing.T) {
	e := func(s string) error { return fmt.Errorf("%s", s) }
	reset := e("read tcp 10.0.0.4:51234->10.0.0.5:9401: read: connection reset by peer")
	for _, c := range []struct {
		name string
		a, b error
		same bool
	}{
		{"another local port", reset, e("read tcp 10.0.0.4:9876->10.0.0.5:9401: read: connection reset by peer"), true},
		{"another time", e("x509: certificate has expired: current time 2026-12-25T09:59:59Z is after 2026-11-30"),
			e("x509: certificate has expired: current time 2027-01-02T10:00:00Z is after 2026-11-30"), true},
		{"another cause", reset, e("read tcp 10.0.0.4:51234->10.0.0.5:9401: i/o timeout"), false},
	} {
		if got := reasonOf(c.a) == reasonOf(c.b); got != c.same {
			t.Errorf("%s: one reason is %t, want %t", c.name, got, c.same)
		}
	}
}

// TestLinks_ReasonsHaveALimit checks a peer that is away with another reason at
// each dial: the lines stop at a number, and start again once it was reached.
func TestLinks_ReasonsHaveALimit(t *testing.T) {
	ca := mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	events := make(linkEvents, 4*maxReasons)
	tr.WatchLinks(events.links())
	ob := newPeerOutbox()
	defer ob.cancel()
	fail := func() {
		for i := range 3 * maxReasons {
			tr.dialed(2, ob, fmt.Errorf("the name is %q", strings.Repeat("x", i)))
		}
	}
	fail()
	if len(events) != maxReasons || len(ob.told) != maxReasons {
		t.Fatalf("%d lines and %d reasons kept, want %d of each", len(events), len(ob.told), maxReasons)
	}
	tr.dialed(2, ob, nil)
	fail()
	if want := 2*maxReasons + 1; len(events) != want {
		t.Fatalf("%d lines after the peer was reached and lost again, want %d", len(events), want)
	}
}

// TestLinks_CloseTellsNothing checks that a dial which Close ended is not told as
// a peer that is away.
func TestLinks_CloseTellsNothing(t *testing.T) {
	ca := mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	events := make(linkEvents, 10)
	tr.WatchLinks(events.links())
	ob := newPeerOutbox()
	ob.cancel()
	tr.dialed(2, ob, context.Canceled)
	events.quiet(t)
}

// TestLinks_RefusedConnections checks that a node whose certificate comes from
// another CA is told, with its address and the reason, and that many attempts
// give one line a minute.
func TestLinks_RefusedConnections(t *testing.T) {
	ca, stranger := mustCA(t), mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	events := make(linkEvents, 10)
	tr.WatchLinks(events.links())

	knock := func() {
		t.Helper()
		conn, derr := tls.Dial("tcp", tr.Addr(), &tls.Config{
			Certificates:       []tls.Certificate{mustNodeCert(t, stranger, 2)},
			MinVersion:         tls.VersionTLS13,
			InsecureSkipVerify: true, //nolint:gosec // what is tested is how the node answers this certificate
		})
		if derr != nil {
			return // the node ended it already
		}
		defer func() { _ = conn.Close() }()
		// The node closes when it has seen the certificate, and by then it has
		// told Links.
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, rerr := conn.Read(make([]byte, 1)); rerr == nil {
			t.Fatal("the node answered a certificate of another CA")
		}
	}
	knock()
	if got := events.next(t); !strings.HasPrefix(got, "refused 127.0.0.1 1: ") || !strings.Contains(got, "certificate") {
		t.Fatalf("told %q", got)
	}
	counted := func(n int) func() bool {
		return func() bool {
			tr.mu.Lock()
			defer tr.mu.Unlock()
			return tr.refusals["127.0.0.1"].n == n
		}
	}
	for i := 1; i <= 3; i++ {
		knock()
		waitFor(t, "the refusal is counted", counted(i))
	}
	events.quiet(t)

	// A minute later the next one is told, with the ones in between.
	tr.mu.Lock()
	tr.refusals["127.0.0.1"].at = time.Now().Add(-refusedEvery)
	tr.mu.Unlock()
	knock()
	if got := events.next(t); !strings.HasPrefix(got, "refused 127.0.0.1 4: ") {
		t.Fatalf("told %q, want four connections", got)
	}
}

// TestLinks_HowAFrameEnds cuts or damages a frame. A link that ends in the
// middle of one ended as links do. What came whole and is no frame is the fault
// of the peer, also when it is a header that was never written, which at the
// end of a file is nothing strange.
func TestLinks_HowAFrameEnds(t *testing.T) {
	var frame bytes.Buffer
	if _, err := persist.WriteBlock(&frame, persist.BlockClusterMessage, []byte("hello")); err != nil {
		t.Fatalf("write a frame: %v", err)
	}
	damaged := func(at int, b byte) []byte {
		raw := bytes.Clone(frame.Bytes())
		raw[at] = b
		return raw
	}
	for _, tc := range []struct {
		name  string
		sent  []byte
		quiet bool
	}{
		{"nothing", nil, true},
		{"a part of a header", frame.Bytes()[:7], true},
		{"a part of a payload", frame.Bytes()[:14], true},
		{"a frame without its last byte", frame.Bytes()[:frame.Len()-1], true},
		{"another magic number", damaged(0, 'x'), false},
		{"a header with no version", damaged(4, 0), false},
		{"a header with no type", damaged(6, 0), false},
		{"a byte of the payload changed", damaged(13, 'x'), false},
	} {
		_, _, err := persist.ReadBlockUpTo(bytes.NewReader(tc.sent), maxFrame)
		if err == nil || quietEnd(err) != tc.quiet {
			t.Errorf("%s: it ends with %v, and quietly: %t, want %t", tc.name, err, quietEnd(err), tc.quiet)
		}
	}
}

// TestLinks_ManyAddresses checks that a scan from many addresses is bounded, in
// memory and in lines, and that the table takes new ones again once the old ones
// are quiet.
func TestLinks_ManyAddresses(t *testing.T) {
	ca := mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()
	events := make(linkEvents, 2*maxRefusals)
	tr.WatchLinks(events.links())
	from := func(i int) net.Addr {
		return &net.TCPAddr{IP: net.ParseIP(fmt.Sprintf("10.0.%d.%d", i/256, i%256)), Port: 40000 + i}
	}
	for i := range 1000 {
		tr.refused(from(i), context.DeadlineExceeded)
	}
	if len(events) != maxRefusals || len(tr.refusals) != maxRefusals {
		t.Fatalf("%d lines and %d addresses for 1000 addresses, want %d of each", len(events), len(tr.refusals), maxRefusals)
	}
	for _, r := range tr.refusals {
		r.at = time.Now().Add(-refusedEvery)
	}
	tr.refused(from(1000), context.DeadlineExceeded)
	if len(events) != maxRefusals+1 {
		t.Fatalf("a new address is not told when the others are quiet")
	}
	if len(tr.refusals) != 1 {
		t.Fatalf("%d addresses are remembered, want the new one alone", len(tr.refusals))
	}
}

// waitFor waits until a condition holds.
func waitFor(t *testing.T, what string, holds func() bool) {
	t.Helper()
	for end := time.Now().Add(10 * time.Second); !holds(); time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("not in 10 s: %s", what)
		}
	}
}

// failingListener is a listener whose next calls of Accept give an error, like
// the ones of a process that has no file left to open.
type failingListener struct {
	net.Listener
	fails atomic.Int64
}

func (l *failingListener) Accept() (net.Conn, error) {
	if l.fails.Add(-1) >= 0 {
		return nil, &net.OpError{Op: "accept", Net: "tcp", Err: syscall.EMFILE}
	}
	return l.Listener.Accept()
}

// TestLinks_ANodeGoesOnAcceptingAfterAnError gives the listener of a node a row
// of errors, twice, a minute apart. Each row is told once, and after it the node
// takes connections again.
func TestLinks_ANodeGoesOnAcceptingAfterAnError(t *testing.T) {
	ca := mustCA(t)
	raw, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	mat := mustMaterial(t, ca, 1)
	ln := &failingListener{Listener: tls.NewListener(raw, &tls.Config{
		Certificates: []tls.Certificate{mat.Cert}, ClientCAs: mat.CA, ClientAuth: tls.RequireAndVerifyClientCert, MinVersion: tls.VersionTLS13})}
	take, in := inbox()
	node := serveTCP(1, ln, take, mat)
	defer func() { _ = node.Close() }()
	events := make(linkEvents, 10)
	node.WatchLinks(events.links())

	for _, peer := range []NodeID{2, 3} {
		// The node waits inside Accept, so this connection is taken, and then
		// come the errors.
		ln.fails.Store(4)
		knock, derr := net.Dial("tcp", node.Addr())
		if derr != nil {
			t.Fatalf("dial: %v", derr)
		}
		if got := events.next(t); got != "deaf: accept tcp: too many open files" {
			t.Fatalf("told %q", got)
		}
		tr, terr := NewTCPTransport(peer, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, peer))
		if terr != nil {
			t.Fatalf("new transport: %v", terr)
		}
		tr.AddPeer(1, node.Addr())
		arrives(t, tr, 1, in, fmt.Sprintf("of node %d", peer))
		_ = tr.Close()
		events.quiet(t)
		_ = knock.Close()
		if got := events.next(t); !strings.HasPrefix(got, "refused 127.0.0.1 1: ") {
			t.Fatalf("told %q", got)
		}
		node.mu.Lock()
		clear(node.refusals)
		node.deafAt = time.Time{}
		node.mu.Unlock()
	}

	// Close ends the wait after an error, however long it is. The ninth error in a
	// row is the first with the longest one.
	const errs = 1 << 40
	ln.fails.Store(errs)
	if c, derr := net.Dial("tcp", node.Addr()); derr == nil {
		defer func() { _ = c.Close() }()
	}
	waitFor(t, "nine errors of Accept", func() bool { return errs-ln.fails.Load() >= 9 })
	began := time.Now()
	_ = node.Close()
	if d := time.Since(began); d > lastAcceptWait/2 {
		t.Fatalf("Close waited %v", d)
	}
}
