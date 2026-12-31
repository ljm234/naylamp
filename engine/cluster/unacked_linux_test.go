package cluster

import (
	"testing"
	"time"
)

// TestTCP_ALinkWithoutAcknowledgementsIsDialedAgain sends more than the buffers
// of a connection hold to a peer that has stopped reading, so the rest is not
// acknowledged, as when the network between the two is gone. The sender has to
// dial again long before the socket timeout of 30 seconds.
func TestTCP_ALinkWithoutAcknowledgementsIsDialedAgain(t *testing.T) {
	ca := mustCA(t)
	block := make(chan struct{})
	peer, err := NewTCPTransport(2, "127.0.0.1:0", func(NodeID, []byte) { <-block }, mustMaterial(t, ca, 2))
	if err != nil {
		t.Fatalf("peer: %v", err)
	}
	defer func() { _ = peer.Close() }()
	tr, err := NewTCPTransport(1, "127.0.0.1:0", func(NodeID, []byte) {}, mustMaterial(t, ca, 1))
	if err != nil {
		t.Fatalf("sender: %v", err)
	}
	defer func() { _ = tr.Close() }()
	defer close(block) // before the two Close, which wait for the handler

	tr.mu.Lock()
	tr.ackTimeout = 500 * time.Millisecond
	tr.mu.Unlock()
	tr.AddPeer(2, peer.Addr())
	frame := make([]byte, 512<<10)
	for range 32 {
		if err := tr.Send(2, frame); err != nil {
			t.Fatalf("send: %v", err)
		}
	}

	// The peer keeps the first link while its handler waits, so a second one is
	// another dial. It takes a frame to dial, and by then the ones above have
	// waited for too long.
	began := time.Now()
	for links := 0; links < 2; time.Sleep(10 * time.Millisecond) {
		if err := tr.Send(2, []byte("again")); err != nil {
			t.Fatalf("send: %v", err)
		}
		if time.Since(began) > 10*time.Second {
			t.Fatalf("no new link in %v, with %v for an acknowledgement", time.Since(began).Round(time.Second), tr.ackTimeout)
		}
		peer.mu.Lock()
		links = len(peer.guests.held)
		peer.mu.Unlock()
	}
	t.Logf("another link after %v", time.Since(began).Round(time.Millisecond))
}
