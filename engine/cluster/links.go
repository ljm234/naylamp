package cluster

import (
	"errors"
	"net"
	"slices"
	"strings"
	"time"
	"unicode"
)

// Links has the functions that a TCPTransport calls when it cannot reach a peer,
// when it reaches it again, and when it turns a connection away. Any of them may
// be nil. They run on the goroutines of the transport, which wait for them, so
// they have to be quick and must not call Close.
type Links struct {
	// Down runs when a peer cannot be dialed. While the peer is away it runs
	// once for each reason and not for each dial, because every frame for that
	// peer is a dial, and for maxReasons of them at most.
	Down func(peer NodeID, addr string, err error)

	// Up runs when a peer that was away is dialed again with success, with the
	// time that has gone by since the first dial that failed.
	Up func(peer NodeID, addr string, away time.Duration)

	// Refused runs when a connection from another machine ends before it is
	// known which peer it comes from, for example because its certificate is not
	// signed by the CA of the cluster. It also runs when one has to make room for
	// another, and when what a peer sends through one cannot be read. The peer
	// itself may not see why: in TLS 1.3 its side of the handshake is over by
	// then. It runs at most once a minute for each address, and n counts the
	// connections from there that ended like this since the last time.
	Refused func(from string, err error, n int)

	// Deaf runs when no connection can be taken, for example because the process
	// has as many files open as it may. It runs at most once a minute.
	Deaf func(err error)
}

const (
	// refusedEvery is the time between two calls of Refused for one address, and
	// between two of Deaf.
	refusedEvery = time.Minute

	// maxRefusals is how many addresses are remembered for that. Past it, the
	// connections of a new address are turned away without a word until one of
	// the others has been quiet for refusedEvery, so a scan of many addresses
	// fills neither the memory nor the log.
	maxRefusals = 64

	// maxReasons is how many reasons are told of a peer while it is away. The
	// text of an error can quote what the other end sent, such as a name in its
	// certificate, so without a limit it could be a new one at each dial.
	maxReasons = 16
)

// refusal is what is remembered of an address whose connections were refused.
type refusal struct {
	at time.Time // when Refused last ran for it
	n  int       // how many there have been since then
}

// WatchLinks sets the functions that are told about the links. It is called
// before the first Send, so that the first dial is not missed.
func (t *TCPTransport) WatchLinks(l Links) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.links = l
}

// dialed tells Links what a dial says of a peer. The writer of that peer calls
// it after every dial.
func (t *TCPTransport) dialed(to NodeID, ob *peerOutbox, err error) {
	if ob.ctx.Err() != nil {
		return // Close ended the dial, which says nothing of the peer
	}
	t.mu.Lock()
	l, addr := t.links, t.peers[to]
	t.mu.Unlock()
	if err == nil {
		if len(ob.told) > 0 && l.Up != nil {
			l.Up(to, addr, time.Since(ob.away))
		}
		ob.told = nil
		return
	}
	why := reasonOf(err)
	if len(ob.told) >= maxReasons || slices.Contains(ob.told, why) {
		return
	}
	if len(ob.told) == 0 {
		ob.away = time.Now()
	}
	ob.told = append(ob.told, why)
	if l.Down == nil {
		return
	}
	// The error of a dial begins with the address, which Down has already.
	if op := (*net.OpError)(nil); errors.As(err, &op) && op.Op == "dial" {
		err = op.Err
	}
	l.Down(to, addr, err)
}

// deaf tells Links that the listener takes no connection. It returns false when
// that is because Close ran.
func (t *TCPTransport) deaf(err error) bool {
	now := time.Now()
	t.mu.Lock()
	tell, closed := t.links.Deaf, t.closed
	if now.Sub(t.deafAt) < refusedEvery {
		tell = nil
	} else {
		t.deafAt = now
	}
	t.mu.Unlock()
	if !closed && tell != nil {
		tell(err)
	}
	return !closed
}

// reasonOf is the text of an error without its digits. Two dials that fail for
// one reason can differ in a local port or in a time, and in nothing else.
func reasonOf(err error) string {
	return strings.Map(func(c rune) rune {
		if unicode.IsDigit(c) {
			return -1
		}
		return c
	}, err.Error())
}

// hostOf is an address without its port, which is another one for each
// connection.
func hostOf(a net.Addr) string {
	if h, _, err := net.SplitHostPort(a.String()); err == nil {
		return h
	}
	return a.String()
}

// refused tells Links about a connection that this node ended by itself.
func (t *TCPTransport) refused(from net.Addr, err error) {
	host, now := hostOf(from), time.Now()
	t.mu.Lock()
	tell := t.links.Refused
	if t.closed || tell == nil {
		t.mu.Unlock()
		return // Close ended the connection, or nobody asks about it
	}
	r := t.refusals[host]
	if r == nil {
		if len(t.refusals) >= maxRefusals {
			for h, old := range t.refusals {
				if now.Sub(old.at) >= refusedEvery {
					delete(t.refusals, h)
				}
			}
		}
		if len(t.refusals) >= maxRefusals {
			t.mu.Unlock()
			return
		}
		r = &refusal{}
		t.refusals[host] = r
	}
	r.n++
	if !r.at.IsZero() && now.Sub(r.at) < refusedEvery {
		t.mu.Unlock()
		return
	}
	n := r.n
	r.n, r.at = 0, now
	t.mu.Unlock()
	tell(host, err, n)
}
