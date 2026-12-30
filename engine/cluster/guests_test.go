package cluster

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"naylamp/engine/cluster/tlstest"
	"naylamp/engine/persist"
)

// crowd is a node's guests, for a test that has no connections: every one of them
// is known by its number, and comes when the clock of the test says.
type crowd struct {
	t   *testing.T
	g   guests
	now time.Time
	n   int
	k   map[*guest]int
}

func newCrowd(t *testing.T, room int) *crowd {
	return &crowd{t: t, g: guests{room: room}, now: time.Now(), k: make(map[*guest]int)}
}

// comes takes one more in, from that address, and with that id if it is not None.
// It fails unless the ones that have to go for it are those.
func (c *crowd) comes(addr string, id NodeID, gone ...int) *guest {
	c.t.Helper()
	in := &guest{addr: addr, since: c.now}
	c.n++
	c.k[in] = c.n
	out, err := c.g.arrive(in)
	if err != nil {
		c.t.Fatalf("there is no room for number %d: %v", c.n, err)
	}
	var went []int
	if out != nil {
		if !errors.Is(out.out, errStranger) {
			c.t.Fatalf("number %d has to go because of %v", c.k[out], out.out)
		}
		went = append(went, c.k[out])
	}
	if id != None {
		if out = c.g.shown(in, id); out != nil {
			if want := fmt.Sprintf("node %d opened %d connections after this one", id, maxGuestsOf); out.out == nil || out.out.Error() != want {
				c.t.Fatalf("number %d has to go because of %v", c.k[out], out.out)
			}
			went = append(went, c.k[out])
		}
	}
	if !slices.Equal(went, gone) {
		c.t.Fatalf("for number %d these go: %v, want %v", c.n, went, gone)
	}
	return in
}

// turnedAway checks that there is no room for one more from that address, and why.
func (c *crowd) turnedAway(addr, why string) {
	c.t.Helper()
	before := len(c.g.held)
	in := &guest{addr: addr, since: c.now}
	if out, err := c.g.arrive(in); out != nil || err == nil || err.Error() != why {
		c.t.Fatalf("one more gives %v and %v", out, err)
	}
	c.g.leave(in)
	if len(c.g.held) != before {
		c.t.Fatalf("%d are held, want %d", len(c.g.held), before)
	}
}

// TestGuests_TheOldestOneGoes fills each limit in turn, and sees who has to go for
// the next one.
func TestGuests_TheOldestOneGoes(t *testing.T) {
	at := func(k int) string { return fmt.Sprintf("10.0.0.%d", k) }
	t.Run("of one address", func(t *testing.T) {
		c := newCrowd(t, 100)
		c.comes(at(2), None)
		c.comes(at(1), 7)
		for range maxStrangersAt {
			c.comes(at(1), None)
		}
		c.now = c.now.Add(patience - 1)
		c.turnedAway(at(1), errStrangers.Error())
		c.now = c.now.Add(1)
		c.comes(at(1), None, 3)
		c.comes(at(1), 8, 4)
		c.comes(at(1), None)
		c.comes(at(1), None, 5)
		c.comes(at(2), None)
	})
	t.Run("of all", func(t *testing.T) {
		c := newCrowd(t, 20)
		c.comes(at(0), 7)
		for k := 1; k < 20; k++ {
			c.comes(at(k), None)
		}
		c.turnedAway(at(30), errStrangers.Error())
		c.now = c.now.Add(patience)
		c.comes(at(30), None, 2)
		first := c.comes(at(31), 8, 3)
		c.g.leave(first)
		c.g.leave(first)
		c.comes(at(32), None)
		c.comes(at(33), None, 4)
	})
	t.Run("of one certificate", func(t *testing.T) {
		c := newCrowd(t, 100)
		c.comes(at(3), 2)
		for range maxGuestsOf {
			c.comes(at(1), 1)
		}
		c.comes(at(4), 1, 2)
		c.comes(at(1), 2)
		c.comes(at(1), 1, 3)
	})
	t.Run("nobody, when all have shown who they are", func(t *testing.T) {
		c := newCrowd(t, 20)
		for k := range 20 {
			c.comes(at(1), NodeID(1+k))
		}
		c.now = c.now.Add(time.Hour)
		c.turnedAway(at(2), "this node has room for 20 connections, and each of them has shown its certificate")
	})
	t.Run("before it has shown who it is", func(t *testing.T) {
		c := newCrowd(t, 1)
		late := c.comes(at(1), None)
		c.now = c.now.Add(patience)
		c.comes(at(2), None, 1)
		if out := c.g.shown(late, 5); out != nil || late.id != None || len(c.g.held) != 1 {
			t.Fatalf("one that had to go is taken in again: %v, %+v", out, late)
		}
	})
}

// TestGuests_FilesOfItsOwn checks how many connections a node takes when its
// process may have few files open.
func TestGuests_FilesOfItsOwn(t *testing.T) {
	for files, want := range map[uint64]int{0: 0, 20: 5, 64: 16, 100: 36, 256: 192, 575: 511, 576: 512, 1024: 512, 1 << 20: 512, math.MaxInt64: 512, math.MaxUint64: 512} {
		if got := roomFor(files); got != want {
			t.Errorf("with %d files it takes %d connections, want %d", files, got, want)
		}
	}
	if files := mayOpen(); files < 20 {
		t.Errorf("this process may have %d files open", files)
	}
}

// silent opens connections to a node that never say anything.
func silent(t *testing.T, node *TCPTransport, n int) []net.Conn {
	t.Helper()
	out := make([]net.Conn, n)
	for i := range out {
		conn, err := net.Dial("tcp", node.Addr())
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		t.Cleanup(func() { _ = conn.Close() })
		out[i] = conn
	}
	return out
}

// ends waits for the node to end a connection, and returns how long it took.
func ends(t *testing.T, conn net.Conn) time.Duration {
	t.Helper()
	began := time.Now()
	_ = conn.SetReadDeadline(began.Add(20 * time.Second))
	_, err := io.Copy(io.Discard, conn)
	if late := net.Error(nil); errors.As(err, &late) && late.Timeout() {
		t.Fatalf("the node did not end the connection: %v", err)
	}
	return time.Since(began)
}

// held is how many connections a node has: the ones that have shown no certificate,
// and the ones of a peer.
func held(node *TCPTransport, peer NodeID) [2]int {
	node.mu.Lock()
	defer node.mu.Unlock()
	var n [2]int
	for _, o := range node.guests.held {
		switch o.id {
		case None:
			n[0]++
		case peer:
			n[1]++
		}
	}
	return n
}

// TestTCP_ConnectionsThatSayNothing opens as many as one address may. Once they
// have been there for a while, a peer at the same one comes in, and the oldest of
// them goes.
func TestTCP_ConnectionsThatSayNothing(t *testing.T) {
	ca := mustCA(t)
	take, in := inbox()
	node, err := NewTCPTransport(1, "127.0.0.1:0", take, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	node.mu.Lock()
	node.dialTimeout = time.Minute
	node.mu.Unlock()
	events := make(linkEvents, 100)
	node.WatchLinks(events.links())

	quiet := silent(t, node, 1)
	waitFor(t, "the first is taken", func() bool { return held(node, 2) == [2]int{1, 0} })
	silent(t, node, maxStrangersAt-1)
	waitFor(t, "every one is taken", func() bool { return held(node, 2) == [2]int{maxStrangersAt, 0} })
	time.Sleep(patience)
	peer, err := NewTCPTransport(2, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = peer.Close() }()
	peer.AddPeer(1, node.Addr())
	arrives(t, peer, 1, in, "hello")
	ends(t, quiet[0])
	if got := held(node, 2); got != [2]int{maxStrangersAt - 1, 1} {
		t.Fatalf("the node has %v", got)
	}
	if got, want := events.next(t), "refused 127.0.0.1 1: "+errStranger.Error(); got != want {
		t.Fatalf("told %q, want %q", got, want)
	}
}

// lateConn is a connection whose other end hears everything a little later, as from
// a machine that is far away.
type lateConn struct{ net.Conn }

func (c lateConn) Write(b []byte) (int, error) {
	time.Sleep(30 * time.Millisecond)
	return c.Conn.Write(b)
}

// TestTCP_ManyPeersAtOnce connects many peers behind one address at the same time,
// more than it may have in their handshake, as after a restart of the node. The
// ones that are turned away try again, and all of them have to get in.
func TestTCP_ManyPeersAtOnce(t *testing.T) {
	const peers = 3 * maxStrangersAt
	ca := mustCA(t)
	node, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	ctx, cancel := context.WithCancel(t.Context())
	var wg sync.WaitGroup
	defer wg.Wait()
	defer cancel()
	for i := range peers {
		cfg := &tls.Config{
			Certificates:       []tls.Certificate{mustNodeCert(t, ca, NodeID(2+i))},
			MinVersion:         tls.VersionTLS13,
			InsecureSkipVerify: true, //nolint:gosec // what is tested is what the node takes
		}
		wg.Go(func() {
			for ctx.Err() == nil {
				if below, derr := net.Dial("tcp", node.Addr()); derr == nil {
					leave := context.AfterFunc(ctx, func() { _ = below.Close() })
					_, _ = io.Copy(io.Discard, tls.Client(lateConn{below}, cfg)) // until the node ends it
					leave()
					_ = below.Close()
				}
				time.Sleep(10 * time.Millisecond)
			}
		})
	}
	waitFor(t, "every peer gets in", func() bool {
		node.mu.Lock()
		defer node.mu.Unlock()
		n := 0
		for _, o := range node.guests.held {
			if o.id != None {
				n++
			}
		}
		return n == peers
	})
}

// TestTCP_AHandshakeThatNeverEnds checks that a connection which says nothing is
// held for as long as a dial may take, and not for as long as a link may be quiet.
func TestTCP_AHandshakeThatNeverEnds(t *testing.T) {
	node, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, mustCA(t), 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	node.mu.Lock()
	node.dialTimeout = 200 * time.Millisecond
	node.mu.Unlock()
	if d := ends(t, silent(t, node, 1)[0]); d > 10*time.Second {
		t.Fatalf("the node held it for %v", d)
	}
}

// TestTCP_ConnectionsOfOneCertificate opens one more with a certificate than it may
// have, and the first of them ends.
func TestTCP_ConnectionsOfOneCertificate(t *testing.T) {
	ca := mustCA(t)
	node, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	events := make(linkEvents, 100)
	node.WatchLinks(events.links())
	cfg := &tls.Config{
		Certificates:       []tls.Certificate{mustNodeCert(t, ca, 2)},
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // what is tested is what the node takes
	}
	dial := func(of int) *tls.Conn {
		conn, derr := tls.Dial("tcp", node.Addr(), cfg)
		if derr != nil {
			t.Fatalf("dial: %v", derr)
		}
		t.Cleanup(func() { _ = conn.Close() })
		waitFor(t, "the connection is one of node 2", func() bool { return held(node, 2) == [2]int{0, of} })
		return conn
	}
	first := dial(1)
	for k := 2; k <= maxGuestsOf; k++ {
		dial(k)
	}
	events.quiet(t)
	dial(maxGuestsOf)
	ends(t, first)
	if got, want := events.next(t), "refused 127.0.0.1 1: node 2 opened 8 connections after this one"; got != want {
		t.Fatalf("told %q, want %q", got, want)
	}
}

// peerConn opens a connection to a node with the certificate of a peer, and
// returns the one of TLS and the one below it.
func peerConn(t *testing.T, ca *tlstest.CA, node *TCPTransport, id NodeID) (*tls.Conn, net.Conn) {
	t.Helper()
	below, err := net.Dial("tcp", node.Addr())
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = below.Close() })
	conn := tls.Client(below, &tls.Config{
		Certificates:       []tls.Certificate{mustNodeCert(t, ca, id)},
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // what is tested is what the node reads
	})
	if err := conn.Handshake(); err != nil {
		t.Fatalf("handshake: %v", err)
	}
	return conn, below
}

// TestTCP_ARecordThatCannotBeRead puts bytes into a link, below TLS, that are no
// record of it. The node ends the link and says which peer it was of.
func TestTCP_ARecordThatCannotBeRead(t *testing.T) {
	ca := mustCA(t)
	node, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	events := make(linkEvents, 10)
	node.WatchLinks(events.links())
	_, below := peerConn(t, ca, node, 3)
	record := append([]byte{23, 3, 3, 0, 32}, make([]byte, 32)...) // application data, of 32 bytes
	if _, werr := below.Write(record); werr != nil {
		t.Fatalf("write: %v", werr)
	}
	ends(t, below)
	if got, want := events.next(t), "refused 127.0.0.1 1: node 3: local error: tls: bad record MAC"; got != want {
		t.Fatalf("told %q, want %q", got, want)
	}
}

// TestTCP_FramesAtTheLimit sends the longest frame there is, which arrives, and
// asks for one more byte, which Send refuses. Then a peer announces a block that
// is longer than any frame, and the node ends that link at the header.
func TestTCP_FramesAtTheLimit(t *testing.T) {
	ca := mustCA(t)
	got := make(chan int, 1)
	node, err := NewTCPTransport(1, "127.0.0.1:0", func(_ NodeID, data []byte) { got <- len(data) }, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = node.Close() }()
	events := make(linkEvents, 10)
	node.WatchLinks(events.links())
	peer, err := NewTCPTransport(2, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = peer.Close() }()
	peer.AddPeer(1, node.Addr())
	frame, err := EncodeMessage(Envelope{From: 2, To: 1, Kind: 1, Payload: make([]byte, MaxMessagePayload)})
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if serr := peer.Send(1, frame); serr != nil {
		t.Fatalf("send the longest frame: %v", serr)
	}
	select {
	case n := <-got:
		if n != len(frame) || n != maxFrame {
			t.Fatalf("%d bytes arrived, want %d, and the limit is %d", n, len(frame), maxFrame)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the longest frame did not arrive")
	}
	if serr := peer.Send(1, append(frame, 0)); !errors.Is(serr, ErrPayloadTooLarge) {
		t.Fatalf("send one more byte: %v, want ErrPayloadTooLarge", serr)
	}

	conn, _ := peerConn(t, ca, node, 3)
	var block bytes.Buffer
	if _, werr := persist.WriteBlock(&block, persist.BlockClusterMessage, nil); werr != nil {
		t.Fatalf("write a block: %v", werr)
	}
	header := block.Bytes()[:persist.BlockOverhead-4]
	binary.LittleEndian.PutUint32(header[len(header)-4:], maxFrame+1)
	if _, werr := conn.Write(header); werr != nil {
		t.Fatalf("write: %v", werr)
	}
	ends(t, conn)
	if said := events.next(t); !strings.HasPrefix(said, "refused 127.0.0.1 1: node 3: "+persist.ErrBlockTooLarge.Error()) {
		t.Fatalf("told %q", said)
	}
}
