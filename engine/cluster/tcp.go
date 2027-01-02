package cluster

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"naylamp/engine/persist"
)

// TCPTransport is the real-network adapter behind the same Transport contract
// SimNet implements: at-most-once, unordered, opaque payloads. Every payload is
// wrapped in the persist CRC block format before touching the socket, so bytes
// on the wire carry the same integrity guarantees as bytes on disk, and the
// block framing doubles as the message delimiter over the stream. Every
// connection is mutual TLS: a peer's identity is the common name of its verified
// certificate, never a self-declared value, so a node cannot claim an identity
// it does not hold a signed certificate for. There is no plaintext mode.
//
// Send never touches a socket. It copies the frame onto a bounded per-peer
// outbox drained by one writer goroutine, the only one that dials that peer and
// writes to it, so the documented Transport contract, "Send queues data for
// delivery", holds literally here. A failed dial or write costs exactly the
// frame that provoked it and the next frame redials; retries belong to the
// protocol above, never to the transport. A link that the peer closes costs
// none, because watch lets go of it when that happens.
//
// Nothing of that comes back to the caller, so a peer that cannot be reached
// and one that has nothing to say look the same to it. WatchLinks tells them
// apart.
type TCPTransport struct {
	self NodeID
	h    Handler
	ln   net.Listener

	// cert and ca are the TLS material, set once at construction and never
	// mutated: cert is presented to peers as both server and client credential,
	// and ca is the authority a peer's certificate must chain to.
	cert tls.Certificate
	ca   *x509.CertPool

	mu       sync.Mutex
	peers    map[NodeID]string
	outboxes map[NodeID]*peerOutbox
	guests   guests
	links    Links
	refusals map[string]*refusal
	deafAt   time.Time // when Links.Deaf last ran
	closed   bool
	done     chan struct{} // closed by Close
	wg       sync.WaitGroup

	// timeout bounds the I/O of an already connected socket, guarded by mu: a read
	// waiting for the next frame and a write draining a frame. Set well above any
	// heartbeat interval so a healthy link never trips it, yet a hung peer is
	// dropped within it instead of blocking forever. A read that expires mid-frame
	// ends the whole connection, so the CRC framing is never left half-consumed.
	//
	// dialTimeout bounds only the connect plus handshake of a new link, on either
	// side of it, guarded by the same mu. It is a separate, much shorter budget
	// than timeout because a dial is where a dead or partitioned peer is
	// discovered, and that discovery must not monopolize the peer's writer for
	// the whole socket timeout per attempt: see defaultDialTimeout.
	//
	// ackTimeout, guarded by the same mu, bounds how long what was sent on an
	// outbound link may wait for its acknowledgement: see defaultAckTimeout.
	timeout     time.Duration
	dialTimeout time.Duration
	ackTimeout  time.Duration
}

// peerOutbox is one peer's outbound lane: a bounded frame queue drained by a
// single writer goroutine, which dials that peer and writes to it. Send only
// enqueues, so no caller ever waits on another node's socket, and the single
// writer keeps the frames toward a peer in order. bytes is how much waits in
// ch. ctx is the writer's stop signal: Close cancels it, which aborts an
// in-flight dial immediately and tells the drain loop to exit. conn is the live
// connection, published under its own mutex so Close can sever it from outside
// and unblock a writer parked inside a kernel write, and so watch can take it
// away when it ends. told and away are for Links: the reasons that Down was
// given since the peer was last reached, and when the first of them came. Only
// the writer uses them.
type peerOutbox struct {
	ch     chan outFrame
	bytes  atomic.Int64
	ctx    context.Context
	cancel context.CancelFunc

	mu   sync.Mutex
	conn *tls.Conn

	told []string
	away time.Time
}

// outFrame is a frame in an outbox, and since when it is there.
type outFrame struct {
	data  []byte
	since time.Time
}

// outboxFrames, outboxBytes and outboxAge bound one peer's outbox. A frame is
// dropped when that many wait, or that many bytes, and it is not sent when it
// has waited for that long. The queue exists to absorb bursts and short
// hiccups, a redial or a briefly slow peer, without unbounded memory; a peer
// stalled for longer legitimately loses frames, because the transport is
// at-most-once and everything above it already retransmits.
//
// The bursts are of the clients. Every operation that waits is a frame, and all
// of them go out at once when a client finds a new leader, or come back at once
// when a node commits them together. A frame that is lost there costs its
// operation a timeout. The limit in bytes is for the batches of raft, of 1MiB
// at most. One frame can go over it, and have up to the 16MiB of
// MaxMessagePayload.
//
// Whoever waits for an answer sends the same again before long: raft offers a
// batch again when it gets none, and the router sends an operation again after
// half a second or more, where a tick is ten milliseconds. So what waits for
// long has its copies behind it. With many of them, a slow link is busy with
// one batch over and over, and a group commits the same writes several times
// when a client is back. That is why the limits are not higher.
const (
	outboxFrames = 4096
	outboxBytes  = 4 << 20
	outboxAge    = time.Second
)

// newPeerOutbox builds an idle outbox; the caller starts its writer.
func newPeerOutbox() *peerOutbox {
	ctx, cancel := context.WithCancel(context.Background())
	return &peerOutbox{ch: make(chan outFrame, outboxFrames), ctx: ctx, cancel: cancel}
}

// put queues a frame, or drops it when the outbox is full. To wait there would
// stop the caller, which the outbox is there to avoid.
func (ob *peerOutbox) put(frame []byte) {
	size := int64(len(frame))
	if ob.bytes.Add(size)-size < outboxBytes {
		select {
		case ob.ch <- outFrame{frame, time.Now()}:
			return
		default:
		}
	}
	ob.bytes.Add(-size)
}

// publish records the live connection so Close can sever it from outside.
func (ob *peerOutbox) publish(c *tls.Conn) {
	ob.mu.Lock()
	ob.conn = c
	ob.mu.Unlock()
}

// current returns the live connection, or nil when the writer must redial.
func (ob *peerOutbox) current() *tls.Conn {
	ob.mu.Lock()
	defer ob.mu.Unlock()
	return ob.conn
}

// closeConn severs the current connection, if any, at the raw socket layer,
// deliberately skipping the TLS close_notify alert: crypto/tls Close writes
// that alert under a hardcoded 5 second budget, so against the full pipe of a
// peer that stopped draining it parks the closer for those 5 seconds on top of
// the already expired write deadline. Every close on this path is the abort of
// a failed or dying link, never the graceful end of a stream, and the CRC
// block framing already makes a truncated frame fail loudly on the reader,
// which drops the connection and lets the peer redial: nothing close_notify
// protects survives this transport anyway. Closing the raw socket also
// unblocks a writer parked inside a kernel write immediately, which is what
// keeps Close prompt.
func (ob *peerOutbox) closeConn() {
	ob.mu.Lock()
	c := ob.conn
	ob.conn = nil
	ob.mu.Unlock()
	if c != nil {
		_ = c.NetConn().Close()
	}
}

// letGo closes a connection that has ended, and forgets it if it is still the
// live one.
func (ob *peerOutbox) letGo(c *tls.Conn) {
	ob.mu.Lock()
	if ob.conn == c {
		ob.conn = nil
	}
	ob.mu.Unlock()
	_ = c.NetConn().Close()
}

// TLSMaterial is the certificate material a transport authenticates with. Cert
// is this node's own certificate, whose common name is the decimal node id, and
// CA is the pool a peer's certificate must chain to. A transport built without
// both refuses to start: there is no unauthenticated mode.
type TLSMaterial struct {
	Cert tls.Certificate
	CA   *x509.CertPool
}

var errTCPClosed = errors.New("cluster: tcp transport is closed")

// defaultSocketTimeout bounds a blocked socket operation. It is generous on
// purpose: a healthy consensus link carries heartbeats far more often, so a read
// never waits this long for the next frame on a live peer, while a peer that has
// gone silent or whose buffer never drains is dropped within it rather than
// hanging a goroutine indefinitely. A timeout is a legitimate at-most-once drop,
// not a transport error: the link is closed and the protocol above redials.
const defaultSocketTimeout = 30 * time.Second

// defaultDialTimeout bounds establishing a new outbound link, the connect plus
// the TLS handshake as a whole. It is deliberately far shorter than
// defaultSocketTimeout because the two guard different things: the socket
// timeout keeps a live but stalled link from parking its writer indefinitely,
// while the dial timeout bounds each connection attempt that writer makes.
// The asymmetry that motivates the split: a crashed process answers a connect
// with a RST, so the dial fails within a round trip and the next frame redials
// at once; a partitioned peer behind a silent drop answers nothing, so the
// connect blocks for the whole budget. No caller ever waits for a dial, but
// this budget is still needed: it keeps a black hole from taking its writer's
// redial cycle for the whole socket timeout per attempt, so the queue keeps
// draining, stale frames keep aging out, and a healed route is retried within
// seconds. A transport Close does not wait even this long: it cancels the
// outbox context, which aborts an in-flight dial immediately. Two seconds sits
// orders of magnitude above a datacenter connect and handshake, which complete
// in milliseconds on a healthy peer.
const defaultDialTimeout = 2 * time.Second

// defaultAckTimeout is how long the other machine may take to acknowledge what
// was sent to it before the link is let go of. TCP sends it again by itself,
// and waits twice as long each time. So when the network goes away for a minute
// and comes back, a link that was open can take most of another minute to be of
// use, and one that is dialed anew takes a second or two. It has to be longer
// than a network or a machine can pause for without being gone, because what is
// on its way is lost with the link.
const defaultAckTimeout = 5 * time.Second

// NewTCPTransport listens on listenAddr over mutual TLS and starts accepting.
// Use ":0" for an ephemeral port and Addr() to discover it. The material is
// required: a nil CA or an empty certificate is an error, because a transport
// without authenticated identity is exactly the vulnerability this layer exists
// to remove. Peers are registered afterwards with AddPeer.
func NewTCPTransport(self NodeID, listenAddr string, h Handler, mat TLSMaterial) (*TCPTransport, error) {
	if self == None {
		return nil, errors.New("cluster: tcp self id 0 is reserved")
	}
	if h == nil {
		return nil, errors.New("cluster: tcp handler is nil")
	}
	if len(mat.Cert.Certificate) == 0 || mat.CA == nil {
		return nil, errors.New("cluster: tcp requires TLS material (a certificate and a CA); there is no plaintext mode")
	}
	// The certificate has to carry the identity this transport claims. self and
	// the material arrive as independent arguments, so a node could be started
	// with the certificate of another. Every peer would then drop every frame
	// it sent, because the declared sender would not be the authenticated one,
	// and nothing on this side would say why. Failing here gives a startup
	// error that names both numbers.
	//
	// Leaf is filled in by LoadX509KeyPair, which is how the daemons build
	// their material. A certificate assembled in memory carries only DER,
	// which is how the tests in this package build theirs, so a nil Leaf is
	// parsed here and not skipped.
	leaf := mat.Cert.Leaf
	if leaf == nil {
		parsed, perr := x509.ParseCertificate(mat.Cert.Certificate[0])
		if perr != nil {
			return nil, fmt.Errorf("cluster: tcp certificate does not parse: %w", perr)
		}
		leaf = parsed
	}
	certID, cerr := nodeIDFromCN(leaf.Subject.CommonName)
	if cerr != nil {
		return nil, fmt.Errorf("cluster: tcp certificate identity: %w", cerr)
	}
	if certID != self {
		return nil, fmt.Errorf("cluster: tcp self id %d presents the certificate of node %d; every peer would attribute this node by the certificate and drop what it sends", self, certID)
	}
	serverCfg := &tls.Config{
		Certificates: []tls.Certificate{mat.Cert},
		ClientCAs:    mat.CA,
		ClientAuth:   tls.RequireAndVerifyClientCert,
		MinVersion:   tls.VersionTLS13,
	}
	rawLn, err := net.Listen("tcp", listenAddr)
	if err != nil {
		return nil, fmt.Errorf("cluster: tcp listen: %w", err)
	}
	return serveTCP(self, tls.NewListener(rawLn, serverCfg), h, mat), nil
}

// serveTCP starts a transport over a listener that speaks TLS.
func serveTCP(self NodeID, ln net.Listener, h Handler, mat TLSMaterial) *TCPTransport {
	t := &TCPTransport{
		self:        self,
		h:           h,
		ln:          ln,
		cert:        mat.Cert,
		ca:          mat.CA,
		peers:       make(map[NodeID]string),
		outboxes:    make(map[NodeID]*peerOutbox),
		guests:      guests{room: roomFor(mayOpen())},
		refusals:    make(map[string]*refusal),
		done:        make(chan struct{}),
		timeout:     defaultSocketTimeout,
		dialTimeout: defaultDialTimeout,
		ackTimeout:  defaultAckTimeout,
	}
	t.wg.Add(1)
	go t.acceptLoop()
	return t
}

// Addr returns the bound listen address (useful with ":0").
func (t *TCPTransport) Addr() string { return t.ln.Addr().String() }

// AddPeer registers where a peer can be dialed.
func (t *TCPTransport) AddPeer(id NodeID, addr string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.peers[id] = addr
}

// socketTimeout returns the current deadline duration, read under the lock so a
// caller that does not already hold mu stays race free against an adjustment
// (the tests shorten it).
func (t *TCPTransport) socketTimeout() time.Duration {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.timeout
}

// Send copies data onto the peer's outbox and returns, so the caller never
// touches a socket and never waits on one: this is the Transport contract
// taken literally, a nil error means the frame was accepted for sending, not
// that it arrived. A full outbox drops the new frame silently, the same
// legitimate at-most-once loss a fault-injecting fabric produces, and the
// protocol above recovers it by retransmission; dropping the newcomer rather
// than evicting keeps every already accepted frame and its order intact, and
// the queue only fills when the peer has already been stalled for longer than
// anything in it stays useful. The only errors are a closed transport, a peer
// with no registered address and a frame that is longer than any the peer would
// read, all of them immediate. The outbox and its writer are created on the
// first Send toward a peer, so AddPeer only registers an address and opens
// nothing.
func (t *TCPTransport) Send(to NodeID, data []byte) error {
	if len(data) > maxFrame {
		return fmt.Errorf("%w: a frame of %d bytes", ErrPayloadTooLarge, len(data))
	}
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return errTCPClosed
	}
	ob, ok := t.outboxes[to]
	if !ok {
		if _, known := t.peers[to]; !known {
			t.mu.Unlock()
			return fmt.Errorf("cluster: tcp has no address for node %d", to)
		}
		ob = newPeerOutbox()
		t.outboxes[to] = ob
		t.wg.Add(1)
		go t.runWriter(to, ob)
	}
	t.mu.Unlock()

	// The caller may reuse its buffer the moment Send returns, and the writer
	// reads the frame later, so the queue needs bytes of its own.
	frame := make([]byte, len(data))
	copy(frame, data)
	ob.put(frame)
	return nil
}

// runWriter is one peer's writer goroutine, the only one that dials that peer
// and writes to it: it drains the outbox in FIFO order, dialing on demand, so
// frames toward one peer never interleave and never ride a caller's goroutine.
// It lets go of the frames that have waited for outboxAge.
// It exits when Close cancels the outbox context; the deferred closeConn
// releases whatever connection is live at that moment.
func (t *TCPTransport) runWriter(to NodeID, ob *peerOutbox) {
	defer t.wg.Done()
	defer ob.closeConn()
	for {
		select {
		case <-ob.ctx.Done():
			return
		case f := <-ob.ch:
			ob.bytes.Add(-int64(len(f.data)))
			if time.Since(f.since) < outboxAge {
				t.writeFrame(to, ob, f.data)
			}
		}
	}
}

// writeFrame delivers one frame, establishing the link first when none is
// live. Every failure loses exactly the current frame and leaves the next one
// to redial, which is the at-most-once contract: the protocol above
// retransmits, the transport never does. A write that waits until its deadline
// delays only this writer.
func (t *TCPTransport) writeFrame(to NodeID, ob *peerOutbox, frame []byte) {
	conn := ob.current()
	if conn == nil {
		c, err := t.dialPeer(ob.ctx, to)
		t.dialed(to, ob, err)
		if err != nil {
			return // the frame is lost; the next frame redials
		}
		ob.publish(c)
		t.wg.Add(1)
		go t.watch(ob, c)
		select {
		case <-ob.ctx.Done():
			// Close ran during the dial, and its sweep may have run before the
			// publish above: close the connection here rather than leak it.
			ob.closeConn()
			return
		default:
		}
		conn = c
	}
	// Only the write has a limit, because watch reads for as long as the link
	// lives. A write does not read: the handshake ended inside the dial, and
	// TLS 1.3 has no other.
	_ = conn.SetWriteDeadline(time.Now().Add(t.socketTimeout()))
	if _, err := persist.WriteBlock(conn, persist.BlockClusterMessage, frame); err != nil {
		// The frame is lost and the link is dead: sever it so the next frame
		// dials fresh.
		ob.closeConn()
	}
}

// watch waits for the end of a link and then lets go of it. This side only
// writes to the link, and a write does not find out in time: on a connection
// that the peer has closed it succeeds, and the frame is lost. So a process that
// takes the place of another one at the same address would miss the first frame
// of every node that had a link to that one. For a client, that is the answer it
// waits for.
//
// The peer sends no frame here, so Read returns only when the link ends. What
// TLS sends by itself, such as the tickets of a session, does not make it
// return.
func (t *TCPTransport) watch(ob *peerOutbox, c *tls.Conn) {
	defer t.wg.Done()
	_, _ = c.Read(make([]byte, 1))
	ob.letGo(c)
}

// dialPeer establishes one outbound mutual TLS link on the writer's
// goroutine. The dial happens outside the transport lock, as it always must:
// holding the lock across it deadlocks two nodes that dial each other at the
// same instant, because each side's acceptLoop needs that lock to admit the
// inbound half of the peer's handshake. ctx is the outbox context, so a
// transport Close aborts an in-flight dial immediately instead of waiting it
// out; the dial timeout bounds the connect plus the TLS handshake as a whole,
// the same budget defaultDialTimeout documents, now enforced where all
// dialing lives. The address is read fresh under the lock so a later AddPeer
// takes effect on the next dial. clientConfig verifies the server chains to
// our CA and that its certificate identity is the exact peer we dialed, so a
// valid but different node cannot impersonate it.
func (t *TCPTransport) dialPeer(ctx context.Context, to NodeID) (*tls.Conn, error) {
	t.mu.Lock()
	addr, ok := t.peers[to]
	dt, at := t.dialTimeout, t.ackTimeout
	t.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("cluster: tcp has no address for node %d", to)
	}
	dctx, cancel := context.WithTimeout(ctx, dt)
	defer cancel()
	d := &tls.Dialer{NetDialer: &net.Dialer{Control: limitUnacked(at)}, Config: t.clientConfig(to)}
	nc, err := d.DialContext(dctx, "tcp", addr)
	if err != nil {
		return nil, err // Links names the peer
	}
	tc, isTLS := nc.(*tls.Conn)
	if !isTLS {
		// tls.Dialer documents the returned connection is always *tls.Conn;
		// this guard only keeps a violated assumption loud instead of silent.
		_ = nc.Close()
		return nil, errors.New("cluster: tls dialer returned a non-TLS connection")
	}
	return tc, nil
}

// clientConfig builds the TLS config for dialing a specific peer. The default
// hostname verification is skipped because a node identity is not a DNS name;
// VerifyConnection does the full check instead: the server certificate must
// chain to our CA and its common name must be the node we dialed.
func (t *TCPTransport) clientConfig(to NodeID) *tls.Config {
	return &tls.Config{
		Certificates:       []tls.Certificate{t.cert},
		RootCAs:            t.ca,
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // VerifyConnection below does the full chain and identity check; the default hostname check does not apply to a node id
		VerifyConnection: func(cs tls.ConnectionState) error {
			return verifyPeerIdentity(cs, t.ca, to)
		},
	}
}

// verifyPeerIdentity checks a presented certificate: it must chain to ca and its
// common name must parse to want. It replaces the default hostname verification,
// which does not apply because a node identity is not a DNS name.
func verifyPeerIdentity(cs tls.ConnectionState, ca *x509.CertPool, want NodeID) error {
	if len(cs.PeerCertificates) == 0 {
		return errors.New("cluster: tls peer presented no certificate")
	}
	leaf := cs.PeerCertificates[0]
	inter := x509.NewCertPool()
	for _, c := range cs.PeerCertificates[1:] {
		inter.AddCert(c)
	}
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: ca, Intermediates: inter}); err != nil {
		return fmt.Errorf("cluster: tls peer certificate not signed by the trusted CA: %w", err)
	}
	got, err := nodeIDFromCN(leaf.Subject.CommonName)
	if err != nil {
		return err
	}
	if got != want {
		return fmt.Errorf("cluster: tls peer identity is node %d, expected node %d", got, want)
	}
	return nil
}

// nodeIDFromCN parses a certificate common name into a node id. The common name
// is the decimal node id, so a peer's identity is exactly what its signed
// certificate carries.
func nodeIDFromCN(cn string) (NodeID, error) {
	v, err := strconv.ParseUint(cn, 10, 64)
	if err != nil {
		return None, fmt.Errorf("cluster: certificate common name %q is not a node id: %w", cn, err)
	}
	id := NodeID(v)
	if id == None {
		return None, errors.New("cluster: certificate common name is the reserved node id 0")
	}
	return id, nil
}

const (
	// firstAcceptWait is how long to wait after an error of Accept. While the
	// errors follow one another the wait is twice as long each time, up to
	// lastAcceptWait.
	firstAcceptWait = 5 * time.Millisecond
	lastAcceptWait  = time.Second
)

// acceptLoop admits inbound connections until Close. Any other error of Accept
// is of a moment, such as a process that has no file left to open. A node that
// gave up there would go on running with nobody able to reach it, so it waits a
// little and asks again.
func (t *TCPTransport) acceptLoop() {
	defer t.wg.Done()
	var wait time.Duration
	for {
		conn, err := t.ln.Accept()
		if err != nil {
			if !t.deaf(err) {
				return
			}
			wait = min(max(firstAcceptWait, 2*wait), lastAcceptWait)
			select {
			case <-t.done:
				return
			case <-time.After(wait):
			}
			continue
		}
		wait = 0
		t.mu.Lock()
		if t.closed {
			t.mu.Unlock()
			_ = conn.Close()
			return
		}
		in := &guest{conn: conn, addr: hostOf(conn.RemoteAddr()), since: time.Now()}
		out, full := t.guests.arrive(in)
		if full == nil {
			t.wg.Add(1)
		}
		t.mu.Unlock()
		if out != nil {
			_ = out.conn.Close() // and its readLoop tells why
		}
		if full != nil {
			_ = conn.Close()
			t.refused(conn.RemoteAddr(), full)
			continue
		}
		go t.readLoop(in)
	}
}

// readLoop learns who the peer is and gives each frame that it sends to the
// handler, under that identity, until the connection ends. Any error of the
// handshake or of a frame ends it: the peer will redial, and whatever was in
// flight is lost (at-most-once).
func (t *TCPTransport) readLoop(in *guest) {
	defer t.wg.Done()
	from, err := t.meet(in)
	for err == nil {
		err = t.take(in.conn, from)
	}
	_ = in.conn.Close()
	t.mu.Lock()
	t.guests.leave(in)
	out, known := in.out, in.id != None
	t.mu.Unlock()
	switch {
	case out != nil:
		err = out
	case known && quietEnd(err):
		return
	case known:
		err = fmt.Errorf("node %d: %w", from, err)
	}
	t.refused(in.conn.RemoteAddr(), err)
}

// meet completes the TLS handshake of a connection and takes the identity of the
// peer from its certificate, which the server config required and verified against
// the CA. So the identity is authenticated, not declared. The other end gives up
// after dialTimeout, so nobody is waited for any longer.
func (t *TCPTransport) meet(in *guest) (NodeID, error) {
	t.mu.Lock()
	limit := t.dialTimeout
	t.mu.Unlock()
	_ = in.conn.SetDeadline(time.Now().Add(limit))
	tlsConn, ok := in.conn.(*tls.Conn)
	if !ok {
		return None, errors.New("cluster: a connection without TLS") // the listener gives none
	}
	if err := tlsConn.Handshake(); err != nil {
		return None, err
	}
	cs := tlsConn.ConnectionState()
	if len(cs.PeerCertificates) == 0 {
		return None, errors.New("cluster: a handshake without a certificate") // the config asks for one
	}
	id, err := nodeIDFromCN(cs.PeerCertificates[0].Subject.CommonName)
	if err != nil {
		return None, err
	}
	t.mu.Lock()
	out := t.guests.shown(in, id)
	t.mu.Unlock()
	if out != nil {
		_ = out.conn.Close()
	}
	return id, nil
}

// take reads one frame and gives it to the handler.
func (t *TCPTransport) take(conn net.Conn, from NodeID) error {
	_ = conn.SetDeadline(time.Now().Add(t.socketTimeout()))
	typ, payload, err := persist.ReadBlockUpTo(conn, maxFrame)
	if err != nil {
		return err
	}
	if typ != persist.BlockClusterMessage {
		return fmt.Errorf("%w: got type %d", ErrWrongBlockType, typ)
	}
	t.mu.Lock()
	closed := t.closed
	t.mu.Unlock()
	if closed {
		return errTCPClosed
	}
	t.h(from, payload)
	return nil
}

// quietEnd reports whether a link ended as links do: the peer closed it or went
// away, or nothing came for a while. Any other error is about what the peer sent.
func quietEnd(err error) bool {
	if op := (*net.OpError)(nil); errors.As(err, &op) {
		return op.Op == "read" // an error of TLS has the same type and another name
	}
	return errors.Is(err, io.EOF) || errors.Is(err, persist.ErrShortBlock)
}

// Close stops the listener, tells every writer to stop, severs every
// connection and waits for all the loops to exit. The order inside the sweep
// matters: the cancel aborts a writer parked in a dial at once, and the raw
// connection close unblocks a writer parked in a kernel write, so the final
// join cannot hang behind a stalled peer, a black-hole dial, or the 5 second
// close_notify budget the closeConn comment explains.
func (t *TCPTransport) Close() error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return nil
	}
	t.closed = true
	close(t.done)
	_ = t.ln.Close()
	for _, ob := range t.outboxes {
		ob.cancel()
		ob.closeConn()
	}
	t.outboxes = make(map[NodeID]*peerOutbox)
	for _, in := range t.guests.held {
		_ = in.conn.Close()
	}
	t.mu.Unlock()
	t.wg.Wait()
	return nil
}
