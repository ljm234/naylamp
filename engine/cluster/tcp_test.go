package cluster

import (
	"bytes"
	"crypto/tls"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"naylamp/engine/cluster/tlstest"
	"naylamp/engine/persist"
)

// mustCA builds a fresh in-memory CA for the mutual TLS tests from the shared
// tlstest package, failing the test on error. The cluster tests and the naylamp
// tests mint identity from the same generator, so the certificate convention
// the transport verifies, that a common name is the decimal node id, lives in
// exactly one place.
func mustCA(t *testing.T) *tlstest.CA {
	t.Helper()
	ca, err := tlstest.NewCA()
	if err != nil {
		t.Fatalf("test ca: %v", err)
	}
	return ca
}

// mustMaterial issues node id's certificate from ca and wraps it as the
// transport material, failing the test on error.
func mustMaterial(t *testing.T, ca *tlstest.CA, id NodeID) TLSMaterial {
	t.Helper()
	return TLSMaterial{Cert: mustNodeCert(t, ca, id), CA: ca.Pool()}
}

// mustNodeCert issues a leaf certificate for one node id, usable as both a
// server and a client credential, with the decimal node id as its common name,
// failing the test on error.
func mustNodeCert(t *testing.T, ca *tlstest.CA, id NodeID) tls.Certificate {
	t.Helper()
	cert, err := ca.NodeCert(uint64(id))
	if err != nil {
		t.Fatalf("node cert %d: %v", id, err)
	}
	return cert
}

// TestTCP_DeadlineUnblocksHungPeer proves the socket read deadline still bites
// under mutual TLS: a peer that completes the handshake with a valid certificate
// and then goes silent must not block the receiver's read loop forever. The
// receiver times the read out and closes the connection, so this test observes
// the close promptly rather than hanging. A timeout is a legitimate at-most-once
// drop, so it is not a transport error.
func TestTCP_DeadlineUnblocksHungPeer(t *testing.T) {
	ca := mustCA(t)
	recv, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = recv.Close() }()

	// Shorten the socket timeout so the test does not wait the generous default.
	// The field is guarded by the transport mutex.
	const timeout = 200 * time.Millisecond
	recv.mu.Lock()
	recv.timeout = timeout
	recv.mu.Unlock()

	// A hung peer: complete the mutual TLS handshake with a valid node 2
	// certificate, then send no frames.
	client := &tls.Config{
		Certificates:       []tls.Certificate{mustNodeCert(t, ca, 2)},
		RootCAs:            ca.Pool(),
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // this test exercises only the receiver's read deadline, not server identity
	}
	conn, err := tls.Dial("tcp", recv.Addr(), client)
	if err != nil {
		t.Fatalf("tls dial: %v", err)
	}
	defer func() { _ = conn.Close() }()

	// The handshake completed on dial. Now stall. The receiver times out after
	// about timeout and closes, which this read observes well within the bound.
	// A safety deadline on our own read keeps the test from hanging if the
	// receiver never times out.
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	start := time.Now()
	if _, rerr := conn.Read(make([]byte, 1)); rerr == nil {
		t.Fatalf("expected the receiver to close the hung connection, got a successful read")
	}
	elapsed := time.Since(start)
	if elapsed > timeout+2*time.Second {
		t.Fatalf("receiver took %v to drop the hung peer, want under %v", elapsed, timeout+2*time.Second)
	}
}

// TestTCP_RejectsUnauthenticatedPeer proves the receiver admits a peer only when
// its certificate is signed by the trusted CA: a certificate from a different CA,
// and no certificate at all, are both rejected, so neither delivers a frame to
// the handler. In TLS 1.3 the client finishes its flight before the server
// verifies the client certificate, so the rejection is not a dial error; the
// test asserts the security property directly, that an unauthenticated peer's
// frame never reaches the handler.
func TestTCP_RejectsUnauthenticatedPeer(t *testing.T) {
	ca := mustCA(t)
	delivered := make(chan NodeID, 1)
	recv, err := NewTCPTransport(1, "127.0.0.1:0", func(from NodeID, _ []byte) { delivered <- from }, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = recv.Close() }()

	// Dial with the given config and, if the client-side handshake completes,
	// try to push a frame. A rejected peer's frame must never be delivered.
	dialAndTrySend := func(cfg *tls.Config) {
		cfg.MinVersion = tls.VersionTLS13
		cfg.InsecureSkipVerify = true //nolint:gosec // the test checks that the server rejects the client, not the reverse
		conn, derr := tls.Dial("tcp", recv.Addr(), cfg)
		if derr != nil {
			return // rejected at dial: nothing to send
		}
		defer func() { _ = conn.Close() }()
		_ = conn.SetDeadline(time.Now().Add(time.Second))
		_, _ = persist.WriteBlock(conn, persist.BlockClusterMessage, []byte("rogue frame"))
	}

	// A certificate from a different CA is not trusted by the receiver.
	rogue := mustCA(t)
	dialAndTrySend(&tls.Config{Certificates: []tls.Certificate{mustNodeCert(t, rogue, 2)}, RootCAs: rogue.Pool()})
	// No client certificate at all is rejected by RequireAndVerifyClientCert.
	dialAndTrySend(&tls.Config{RootCAs: ca.Pool()})

	select {
	case from := <-delivered:
		t.Fatalf("an unauthenticated peer was admitted: it delivered a frame attributed to node %d", from)
	case <-time.After(500 * time.Millisecond):
		// Nothing delivered: both unauthenticated peers were rejected.
	}
}

// TestTCP_RejectsTrustedCertificateWithWrongNodeID checks the identity on the
// dialing side: a certificate the cluster's own CA really did sign, whose
// common name is a different node than the one being dialed.
//
// There are two directions, dial and accept, and two properties, chain and
// identity. This test is dial and identity.
// TestTCP_AttributesFrameToCertificateIdentity is accept and identity,
// TestTCP_RejectsUnauthenticatedPeer is accept and chain, and
// TestTCP_RejectsServerCertificateNotSignedByTheClusterCA is dial and chain.
//
// Only the dialer can check this, because only it chose which node to
// reach. Without the check, any holder of a valid cluster certificate that
// sits on another node's address would be dialed, trusted, and fed that
// node's consensus traffic.
//
// The impostor is a real transport carrying node 7's certificate, and the
// sender is told node 2 lives at its address. In TLS 1.3 the client verifies
// the server's flight before sending its own, so the connection dies inside the
// dial and takes the frame with it.
//
// The control runs first: the same sender, address and certificates, with the
// expected id corrected to 7, and the frame arrives. The silence afterwards can
// then only be the wrong identity, and not a wrong address or a transport that
// never sent. The wait is two seconds, hundreds of times what the control
// takes, because an impostor that was only slow would go unnoticed.
func TestTCP_RejectsTrustedCertificateWithWrongNodeID(t *testing.T) {
	ca := mustCA(t)

	// The impostor holds node 7's certificate, signed by the CA the whole
	// cluster trusts. It is a legitimate member presenting legitimate material,
	// which is exactly what makes it the interesting attacker.
	delivered := make(chan []byte, 2)
	impostor, err := NewTCPTransport(7, "127.0.0.1:0", func(_ NodeID, data []byte) {
		delivered <- append([]byte(nil), data...)
	}, mustMaterial(t, ca, 7))
	if err != nil {
		t.Fatalf("impostor transport: %v", err)
	}
	defer func() { _ = impostor.Close() }()

	sender, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("sender transport: %v", err)
	}
	defer func() { _ = sender.Close() }()

	// The control: dial the impostor as the node it actually is.
	const control = "addressed to node 7"
	sender.AddPeer(7, impostor.Addr())
	if serr := sender.Send(7, []byte(control)); serr != nil {
		t.Fatalf("send toward the certificate's own id: %v", serr)
	}
	select {
	case data := <-delivered:
		if string(data) != control {
			t.Fatalf("the control delivered %q, want %q", data, control)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("the control frame never arrived, so this test cannot tell a refused identity from a broken link")
	}

	// The impersonation: the same listener, now dialed as node 2. Its
	// certificate says 7, so the dialer must refuse the connection.
	sender.AddPeer(2, impostor.Addr())
	if serr := sender.Send(2, []byte("addressed to node 2")); serr != nil {
		t.Fatalf("send toward the impersonated id: %v", serr)
	}
	select {
	case data := <-delivered:
		t.Fatalf("a certificate for node 7 was accepted as node 2 and delivered %q: any holder of a cluster certificate can stand in for any node", data)
	case <-time.After(2 * time.Second):
		// Nothing arrived: the dialer refused an identity it did not ask for.
	}
}

// TestTCP_AttributesFrameToCertificateIdentity checks the identity on the
// accepting side. A listener has no id to expect, so what it must do is
// take the identity it gives the handler from the verified certificate
// and from nowhere else.
//
// The peer holds node 9's certificate and sends a well formed envelope whose
// own From field declares node 2, as a node would to pass itself off as
// another. The receiver must attribute the frame to 9.
//
// This is about the id the transport gives. The layers above read the From of
// the envelope, and Host.deliver and RouterHost.deliver, in engine/naylamp,
// refuse a frame whose two ids differ.
func TestTCP_AttributesFrameToCertificateIdentity(t *testing.T) {
	ca := mustCA(t)
	const (
		certID    NodeID = 9
		claimedID NodeID = 2
	)

	attributed := make(chan NodeID, 1)
	recv, err := NewTCPTransport(1, "127.0.0.1:0", func(from NodeID, _ []byte) { attributed <- from }, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("recv transport: %v", err)
	}
	defer func() { _ = recv.Close() }()

	// A well formed envelope declaring a sender this peer holds no certificate
	// for. The transport treats the payload as opaque and never reads that
	// field. The declaration is there so that a transport that started to
	// prefer it would fail here.
	frame, err := EncodeMessage(Envelope{From: claimedID, To: 1, Kind: 7, Payload: []byte("a node id this peer cannot prove")})
	if err != nil {
		t.Fatalf("encode envelope: %v", err)
	}

	client := &tls.Config{
		Certificates:       []tls.Certificate{mustNodeCert(t, ca, certID)},
		RootCAs:            ca.Pool(),
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // the receiver's attribution is what this test checks; the dialer's own identity check is covered by TestTCP_RejectsTrustedCertificateWithWrongNodeID
	}
	conn, err := tls.Dial("tcp", recv.Addr(), client)
	if err != nil {
		t.Fatalf("tls dial with valid node %d material: %v", certID, err)
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	// The transport block wraps the envelope block, the same double framing
	// writeFrame puts on the wire for a frame produced above it.
	if _, werr := persist.WriteBlock(conn, persist.BlockClusterMessage, frame); werr != nil {
		t.Fatalf("write frame: %v", werr)
	}

	select {
	case from := <-attributed:
		if from == claimedID {
			t.Fatalf("the receiver took the id the frame declared: it attributed the frame to node %d while the presented certificate names node %d", claimedID, certID)
		}
		if from != certID {
			t.Fatalf("frame attributed to node %d, want node %d, the common name of the certificate the peer presented", from, certID)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("the frame never reached the handler: a peer with valid cluster material must be admitted and attributed, not dropped")
	}
}

// TestTCP_RejectsServerCertificateNotSignedByTheClusterCA checks the chain on
// the dialing side, the leaf.Verify call in verifyPeerIdentity: a certificate
// carrying the right node id that no cluster authority ever signed.
//
// verifyPeerIdentity checks the chain and the identity in sequence, and from
// outside both refusals look alike. So the impostor's common name is the id
// being dialed, and only the chain can refuse it.
//
// A listener checks the chain of a client with RequireAndVerifyClientCert, and
// TestTCP_RejectsUnauthenticatedPeer covers that. The certificate of the server
// is seen only by the side that dials. Without this check, anyone able to
// occupy a peer's address would be fed that node's consensus traffic with a
// certificate they signed themselves.
//
// The impostor trusts the real cluster CA for the clients it admits, so that it
// does not turn the frame away for a reason of its own.
//
// The control runs first and changes one thing. Both senders carry the
// same node 1 certificate, dial the same address and expect the same node
// id, and the control trusts the authority of the impostor. Its frame
// arrives, so the silence afterwards can only be about the chain. The wait
// is sized as in the test above.
func TestTCP_RejectsServerCertificateNotSignedByTheClusterCA(t *testing.T) {
	ca := mustCA(t)
	stranger := mustCA(t)
	const impersonated NodeID = 2

	// The impostor: node 2's common name on a certificate the cluster CA never
	// signed, and it admits clients holding real cluster material.
	delivered := make(chan []byte, 2)
	impostor, err := NewTCPTransport(impersonated, "127.0.0.1:0", func(_ NodeID, data []byte) {
		delivered <- append([]byte(nil), data...)
	}, TLSMaterial{Cert: mustNodeCert(t, stranger, impersonated), CA: ca.Pool()})
	if err != nil {
		t.Fatalf("impostor transport: %v", err)
	}
	defer func() { _ = impostor.Close() }()

	// One certificate, shared by both senders, so the two differ in their
	// trusted root and in nothing else.
	senderCert := mustNodeCert(t, ca, 1)

	// The control trusts the stranger authority, so the chain check it runs is
	// the one that passes.
	control, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, TLSMaterial{Cert: senderCert, CA: stranger.Pool()})
	if err != nil {
		t.Fatalf("control transport: %v", err)
	}
	defer func() { _ = control.Close() }()

	const controlFrame = "dialed while trusting the authority that signed it"
	control.AddPeer(impersonated, impostor.Addr())
	if serr := control.Send(impersonated, []byte(controlFrame)); serr != nil {
		t.Fatalf("control send: %v", serr)
	}
	select {
	case data := <-delivered:
		if string(data) != controlFrame {
			t.Fatalf("the control delivered %q, want %q", data, controlFrame)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("the control frame never arrived, so this test cannot tell a refused chain from a broken link")
	}

	// The real sender trusts only the cluster CA, which is the production
	// configuration. Same certificate, same address, same expected id.
	sender, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, TLSMaterial{Cert: senderCert, CA: ca.Pool()})
	if err != nil {
		t.Fatalf("sender transport: %v", err)
	}
	defer func() { _ = sender.Close() }()

	sender.AddPeer(impersonated, impostor.Addr())
	if serr := sender.Send(impersonated, []byte("dialed while trusting the cluster CA alone")); serr != nil {
		t.Fatalf("send toward the unsigned impostor: %v", serr)
	}
	select {
	case data := <-delivered:
		t.Fatalf("a server certificate no cluster authority signed was accepted as node %d and delivered %q: anyone who can occupy a peer's address can be dialed as that peer", impersonated, data)
	case <-time.After(2 * time.Second):
		// Nothing arrived: the dialer refused a certificate that chains nowhere
		// it trusts, even though the id on it was the id it asked for.
	}
}

// TestTCP_TrafficIsEncrypted proves the payload never crosses the wire in the
// clear. A transparent byte-copying proxy sits in front of the receiver and
// records the client to server bytes; the sender delivers a known marker over
// mutual TLS, and the marker must not appear literally in the captured bytes.
func TestTCP_TrafficIsEncrypted(t *testing.T) {
	ca := mustCA(t)
	got := make(chan []byte, 1)
	recv, err := NewTCPTransport(2, "127.0.0.1:0", func(_ NodeID, data []byte) {
		got <- append([]byte(nil), data...)
	}, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("recv transport: %v", err)
	}
	defer func() { _ = recv.Close() }()

	proxy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("proxy listen: %v", err)
	}
	defer func() { _ = proxy.Close() }()
	var mu sync.Mutex
	var wire []byte
	go func() {
		c, aerr := proxy.Accept()
		if aerr != nil {
			return
		}
		up, derr := net.Dial("tcp", recv.Addr())
		if derr != nil {
			_ = c.Close()
			return
		}
		// client to server: tee into wire, then relay.
		go func() {
			buf := make([]byte, 4096)
			for {
				n, rerr := c.Read(buf)
				if n > 0 {
					mu.Lock()
					wire = append(wire, buf[:n]...)
					mu.Unlock()
					if _, werr := up.Write(buf[:n]); werr != nil {
						break
					}
				}
				if rerr != nil {
					break
				}
			}
			_ = up.Close()
			_ = c.Close()
		}()
		// server to client: plain relay.
		go func() {
			_, _ = io.Copy(c, up)
			_ = c.Close()
			_ = up.Close()
		}()
	}()

	sender, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("sender transport: %v", err)
	}
	defer func() { _ = sender.Close() }()
	// Dial the proxy, which relays bytes transparently to recv; the TLS session
	// is end to end between sender and recv, so the sender still verifies recv's
	// certificate identity.
	sender.AddPeer(2, proxy.Addr().String())

	marker := []byte("PLAINTEXT-MARKER-do-not-find-me-on-the-wire")
	if serr := sender.Send(2, marker); serr != nil {
		t.Fatalf("send: %v", serr)
	}

	select {
	case data := <-got:
		if string(data) != string(marker) {
			t.Fatalf("recv delivered %q, want %q", data, marker)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("timeout waiting for delivery through the proxy")
	}

	mu.Lock()
	captured := append([]byte(nil), wire...)
	mu.Unlock()
	if len(captured) == 0 {
		t.Fatalf("no bytes captured on the wire")
	}
	if bytes.Contains(captured, marker) {
		t.Fatalf("the plaintext payload appeared on the wire; traffic is not encrypted")
	}
}

// TestTCP_SimultaneousDialConverges reproduces the mutual-dial deadlock and
// proves it is fixed. Two transports dial each other at the same instant: were
// the dial held under the transport lock, each side would hold its own lock
// waiting for the peer's TLS ServerHello while the peer's acceptLoop is blocked
// on that same lock, so neither handshake would begin and both dials would hang
// until the socket timeout fired. Dialing outside the lock lets both handshakes
// proceed and both frames arrive almost immediately.
//
// The socket timeout is deliberately left at its generous default: that default
// is what makes the bound discriminating. With the fix the frames converge in
// milliseconds; with the deadlock both dials block for the full socket timeout,
// far past the bound below, so this test fails fast rather than hanging.
func TestTCP_SimultaneousDialConverges(t *testing.T) {
	ca := mustCA(t)
	got1 := make(chan NodeID, 1)
	got2 := make(chan NodeID, 1)
	t1, err := NewTCPTransport(1, "127.0.0.1:0", func(from NodeID, _ []byte) { got1 <- from }, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("transport 1: %v", err)
	}
	defer func() { _ = t1.Close() }()
	t2, err := NewTCPTransport(2, "127.0.0.1:0", func(from NodeID, _ []byte) { got2 <- from }, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("transport 2: %v", err)
	}
	defer func() { _ = t2.Close() }()
	t1.AddPeer(2, t2.Addr())
	t2.AddPeer(1, t1.Addr())

	// Release both Sends at the same instant so the two dials race head-on, the
	// condition that deadlocks a lock-held dial. A send error is reported so a
	// non-deadlock failure (a refused dial) is diagnosed rather than masked.
	var ready sync.WaitGroup
	ready.Add(2)
	start := make(chan struct{})
	errc := make(chan error, 2)
	go func() {
		ready.Done()
		<-start
		if e := t1.Send(2, []byte("from 1")); e != nil {
			errc <- e
		}
	}()
	go func() {
		ready.Done()
		<-start
		if e := t2.Send(1, []byte("from 2")); e != nil {
			errc <- e
		}
	}()
	ready.Wait()
	close(start)

	// Both frames must arrive well within the bound. With the deadlock each dial
	// would block for the full default socket timeout, so this 5s bound fails
	// fast. On success the frames arrive in milliseconds.
	deadline := time.After(5 * time.Second)
	for range 2 {
		select {
		case from := <-got1:
			if from != 2 {
				t.Fatalf("transport 1 received a frame attributed to node %d, want 2", from)
			}
		case from := <-got2:
			if from != 1 {
				t.Fatalf("transport 2 received a frame attributed to node %d, want 1", from)
			}
		case <-deadline:
			select {
			case e := <-errc:
				t.Fatalf("frames did not converge within 5s (a send failed: %v); the mutual dial may have deadlocked", e)
			default:
				t.Fatalf("frames did not converge within 5s: the mutual dial deadlocked")
			}
		}
	}
}

// TestTCPSendBoundedByDialTimeout checks that a Send toward an unreachable peer
// never parks the caller. The peer address is 192.0.2.1:9, in the TEST-NET-1
// block RFC 5737 reserves for documentation and which no host routes, so a
// connect there never completes. Send copies the frame onto the outbox of the
// peer and returns nil. The dial happens on the peer's writer goroutine, where
// dialTimeout bounds every attempt, and a failed dial costs the frame that
// provoked it, which at-most-once permits.
//
// The assertion is about how long the caller waits, and not about delivery.
func TestTCPSendBoundedByDialTimeout(t *testing.T) {
	ca := mustCA(t)
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	defer func() { _ = tr.Close() }()

	// Shorten the dial timeout so the test does not wait the generous default. The
	// field is guarded by the transport mutex, the same pattern the socket-timeout
	// test uses.
	const dialTimeout = 100 * time.Millisecond
	tr.mu.Lock()
	tr.dialTimeout = dialTimeout
	tr.mu.Unlock()

	// A black hole: TEST-NET-1, reserved and unrouted, so the connect never
	// completes. Port 9 (discard) is conventional for a destination that answers
	// nothing.
	tr.AddPeer(2, "192.0.2.1:9")

	start := time.Now()
	serr := tr.Send(2, []byte("frame"))
	elapsed := time.Since(start)

	// The outbox contract: a Send toward a peer with a registered address is
	// accepted for sending, and the dial failure that follows on the writer is
	// a silent at-most-once loss, never the caller's error.
	if serr != nil {
		t.Fatalf("Send to a registered peer must be accepted for sending under the outbox contract, got %v", serr)
	}
	// An enqueue takes microseconds, so 2s only catches a blocking path, and
	// leaves room for a loaded CI host.
	if elapsed >= 2*time.Second {
		t.Fatalf("Send took %v, want under 2s: the caller is riding a socket wait again", elapsed)
	}
	t.Logf("Send to a black hole returned in %v", elapsed)
}

// TestTCPSendBoundedWhenPeerStopsDraining checks that Send returns
// promptly when a connected peer stops reading. On a node the caller is
// the consensus ticker or an inbound read loop, so a Send that waited for
// the socket would stop the node. The per-peer outbox makes Send either
// queue the frame or drop it.
//
// The receiver completes the mutual TLS handshake, reads one frame and then
// parks inside the handler, so every byte after the first frame stays in the
// kernel buffers until they fill. The sender pushes up to 64 frames of 512 KiB,
// 32 MiB in total, which exceeds what any loopback pair can buffer. The bound
// of 500ms is far above a loopback write and the first dial with its handshake,
// and far below the 2s socket timeout a blocking write would wait for.
//
// The assertion is about time and not about the result of Send: an error and a
// dropped frame are both legitimate under the at-most-once contract.
func TestTCPSendBoundedWhenPeerStopsDraining(t *testing.T) {
	ca := mustCA(t)

	// The receiver stops draining after one frame: the handler parks on block,
	// and the read loop, which calls it synchronously, parks with it.
	block := make(chan struct{})
	recv, err := NewTCPTransport(2, "127.0.0.1:0", func(NodeID, []byte) { <-block }, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("recv transport: %v", err)
	}
	defer func() { _ = recv.Close() }()

	sender, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("sender transport: %v", err)
	}
	defer func() { _ = sender.Close() }()

	// Declared after the Close defers so it runs first on unwind (defers are
	// LIFO): it releases the parked handler before the Close calls join their
	// read loops, otherwise Close would wait on a read loop that is still
	// stuck inside the handler.
	defer close(block)

	// Shorten the sender's socket timeout so the expected red does not park
	// the test for the generous 30s default. The field is guarded by the
	// transport mutex, the same pattern the read-deadline test uses.
	const socketTimeout = 2 * time.Second
	sender.mu.Lock()
	sender.timeout = socketTimeout
	sender.mu.Unlock()

	sender.AddPeer(2, recv.Addr())

	// One reused payload keeps allocation out of the timing. A legitimate
	// Send either fits the buffers (microseconds) or blocks until the write
	// deadline (the full socket timeout), so the bound discriminates cleanly.
	payload := make([]byte, 512<<10)
	const bound = 500 * time.Millisecond
	var worst time.Duration
	for i := range 64 {
		start := time.Now()
		_ = sender.Send(2, payload) // result ignored on purpose: the contract is the caller's latency, not delivery
		elapsed := time.Since(start)
		if elapsed > worst {
			worst = elapsed
		}
		if elapsed >= bound {
			t.Fatalf("Send %d blocked the caller for %v toward a connected peer that stopped draining; the transport must never block the caller (bound %v, socket timeout %v)",
				i+1, elapsed, bound, socketTimeout)
		}
	}
	t.Logf("64 sends of 512 KiB returned promptly (worst %v): the caller-latency contract holds", worst)
}

// TestTCP_AcceptsMaterialWhoseCommonNameIsTheSelfID checks that the guard of
// the constructor accepts the right certificate. A guard that refused every one
// would pass the test below.
//
// A certificate built in memory carries DER and no parsed Leaf, so the guard
// has to parse it. If it let a missing Leaf through, every transport in this
// package's tests would be built without the identity ever being looked at.
func TestTCP_AcceptsMaterialWhoseCommonNameIsTheSelfID(t *testing.T) {
	ca := mustCA(t)
	mat := mustMaterial(t, ca, 4)
	if mat.Cert.Leaf != nil {
		t.Fatalf("this test is meant to exercise the unparsed-Leaf path and the material arrived parsed")
	}
	tr, err := NewTCPTransport(4, "127.0.0.1:0", func(NodeID, []byte) {}, mat)
	if err != nil {
		t.Fatalf("well provisioned material was refused: %v", err)
	}
	defer func() { _ = tr.Close() }()
}

// TestTCP_RejectsMaterialWhoseCommonNameIsNotTheSelfID is the guard itself:
// a node started with the certificate of another one must fail at
// construction. The error has to name both numbers, so that the operator
// knows which of the two is wrong.
func TestTCP_RejectsMaterialWhoseCommonNameIsNotTheSelfID(t *testing.T) {
	ca := mustCA(t)
	_, err := NewTCPTransport(4, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 9))
	if err == nil {
		t.Fatalf("a transport claiming id 4 accepted node 9's certificate; every peer would drop what it sends")
	}
	msg := err.Error()
	if !strings.Contains(msg, "4") || !strings.Contains(msg, "9") {
		t.Fatalf("the error must name both the claimed id and the certificate's, got %q", msg)
	}
}

// inbox is a handler that keeps the frames in a channel.
func inbox() (Handler, <-chan string) {
	c := make(chan string, 16)
	return func(_ NodeID, data []byte) { c <- string(data) }, c
}

// arrives sends one frame, once, and fails the test if it does not get there.
func arrives(t *testing.T, tr *TCPTransport, to NodeID, in <-chan string, frame string) {
	t.Helper()
	if err := tr.Send(to, []byte(frame)); err != nil {
		t.Fatalf("send: %v", err)
	}
	select {
	case got := <-in:
		if got != frame {
			t.Fatalf("got the frame %q, want %q", got, frame)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("the frame %q did not arrive", frame)
	}
}

// letsGo waits until the transport has no live link to that peer.
func letsGo(t *testing.T, tr *TCPTransport, to NodeID) {
	t.Helper()
	tr.mu.Lock()
	ob := tr.outboxes[to]
	tr.mu.Unlock()
	for end := time.Now().Add(5 * time.Second); ob.current() != nil; time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("the peer closed the link, and the sender still has it")
		}
	}
}

// TestTCP_ALinkThatThePeerClosesCostsNoFrame has the peer close the link for
// the two reasons that it has: nothing came on it for a while, and its process
// ended. A frame that is sent after that, once, has to arrive, also when
// another process has taken the address by then.
func TestTCP_ALinkThatThePeerClosesCostsNoFrame(t *testing.T) {
	ca := mustCA(t)
	handler, in := inbox()
	peer, err := NewTCPTransport(2, "127.0.0.1:0", handler, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("peer: %v", err)
	}
	defer func() { _ = peer.Close() }()
	peer.mu.Lock()
	peer.timeout = 200 * time.Millisecond
	peer.mu.Unlock()

	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("sender: %v", err)
	}
	defer func() { _ = tr.Close() }()
	tr.AddPeer(2, peer.Addr())
	arrives(t, tr, 2, in, "the first one")

	letsGo(t, tr, 2)
	arrives(t, tr, 2, in, "after a silence")

	if err := peer.Close(); err != nil {
		t.Fatalf("close the peer: %v", err)
	}
	letsGo(t, tr, 2)
	handler, in = inbox()
	next, err := NewTCPTransport(2, peer.Addr(), handler, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("the process after it: %v", err)
	}
	defer func() { _ = next.Close() }()
	arrives(t, tr, 2, in, "to the process after it")
}

// TestPeerOutbox_TheEndOfAnOldLinkLeavesTheNewOne has the end of a link noticed
// when another one has taken its place already.
func TestPeerOutbox_TheEndOfAnOldLinkLeavesTheNewOne(t *testing.T) {
	link := func() *tls.Conn {
		c, _ := net.Pipe()
		return tls.Client(c, &tls.Config{MinVersion: tls.VersionTLS13})
	}
	ob, before, now := newPeerOutbox(), link(), link()
	ob.publish(before)
	ob.closeConn()
	ob.publish(now)
	ob.letGo(before)
	if ob.current() != now {
		t.Fatal("the end of a link took away the one that came after it")
	}
}

// notYet returns a transport and a peer of it, 2, which takes no connection
// until serve is called. By then the writer of that peer waits for its first
// link, so what is sent to it waits in the outbox. serve returns what arrives.
func notYet(t *testing.T) (tr *TCPTransport, serve func() <-chan string) {
	t.Helper()
	ca := mustCA(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	tr, err = NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("new transport: %v", err)
	}
	t.Cleanup(func() { _ = tr.Close() })
	tr.AddPeer(2, ln.Addr().String())
	return tr, func() <-chan string {
		in, mat := make(chan string, 10_000), mustMaterial(t, ca, 2)
		peer := serveTCP(2, tls.NewListener(ln, &tls.Config{Certificates: []tls.Certificate{mat.Cert}, ClientCAs: mat.CA, ClientAuth: tls.RequireAndVerifyClientCert, MinVersion: tls.VersionTLS13}),
			func(_ NodeID, data []byte) { in <- string(data) }, mat)
		t.Cleanup(func() { _ = peer.Close() })
		return in
	}
}

// TestTCP_WhatWaitsForALinkArrives sends as many frames as a client with
// thousands of operations when it finds a new leader, before there is a link.
// All of them have to arrive, in their order.
func TestTCP_WhatWaitsForALinkArrives(t *testing.T) {
	tr, serve := notYet(t)
	const frames = 4000
	for i := range frames {
		if err := tr.Send(2, strconv.AppendInt(nil, int64(i), 10)); err != nil {
			t.Fatalf("send: %v", err)
		}
	}
	in := serve()
	for i := range frames {
		select {
		case got := <-in:
			if got != strconv.Itoa(i) {
				t.Fatalf("frame %d is %q", i, got)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("%d frames of %d arrive", i, frames)
		}
	}
}

// TestTCP_WhatWaitsForALinkHasALimit sends seventy frames of 1 MiB before there
// is a link. The first one is out of the outbox by then, and 4 MiB of the
// others can wait. When they have been sent there is room again, whatever was
// dropped.
func TestTCP_WhatWaitsForALinkHasALimit(t *testing.T) {
	tr, serve := notYet(t)
	frame := make([]byte, 1<<20)
	for i := range 70 {
		if err := tr.Send(2, frame); err != nil {
			t.Fatalf("send: %v", err)
		}
		if i == 0 {
			ob := tr.outboxes[2]
			waitFor(t, "the writer has taken the first frame", func() bool { return ob.bytes.Load() == 0 })
		}
	}
	in := serve()
	for i := range 5 {
		select {
		case <-in:
		case <-time.After(5 * time.Second):
			t.Fatalf("%d frames of 1 MiB arrive, want 5", i)
		}
	}
	arrives(t, tr, 2, in, "the last one")
}

// TestTCP_AFrameLongerThanTheLimit sends one that is longer than all that can
// wait. It has to arrive when there is room for a short one, or an entry of
// that length would never get to a peer that others write to.
func TestTCP_AFrameLongerThanTheLimit(t *testing.T) {
	tr, serve := notYet(t)
	long := strings.Repeat("a", MaxMessagePayload)
	for _, frame := range []string{"the first one", "a short one", long, "one more"} {
		if err := tr.Send(2, []byte(frame)); err != nil {
			t.Fatalf("send: %v", err)
		}
	}
	in := serve()
	for _, want := range []string{"the first one", "a short one", long} {
		select {
		case got := <-in:
			if got != want {
				t.Fatalf("%d bytes arrive, want %d", len(got), len(want))
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("the frame of %d bytes does not arrive", len(want))
		}
	}
	arrives(t, tr, 2, in, "the last one")
}

// TestTCP_WhatWaitedForTooLongIsNotSent has some frames wait for a link for a
// second. Only the ones that came later arrive, after the one that the link was
// made for.
func TestTCP_WhatWaitedForTooLongIsNotSent(t *testing.T) {
	tr, serve := notYet(t)
	send := func(frame string) {
		if err := tr.Send(2, []byte(frame)); err != nil {
			t.Fatalf("send: %v", err)
		}
	}
	send("the first one")
	for range 20 {
		send("an old one")
	}
	time.Sleep(outboxAge)
	send("a new one")
	in := serve()
	for _, want := range []string{"the first one", "a new one"} {
		select {
		case got := <-in:
			if got != want {
				t.Fatalf("%q arrives, want %q", got, want)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("%q does not arrive", want)
		}
	}
}
