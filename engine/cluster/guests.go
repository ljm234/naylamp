package cluster

import (
	"errors"
	"fmt"
	"net"
	"slices"
	"time"
)

const (
	// maxGuests is how many connections from other machines a node holds, when
	// its process may have that many files open and ownFiles more. Each peer needs
	// one, and so does a client.
	maxGuests = 512

	// maxGuestsOf is how many of them can have one certificate. A peer opens one.
	// When it loses its power, the node has the one from before too until it
	// notices.
	maxGuestsOf = 8

	// maxStrangersAt is how many can come from one address and be in their
	// handshake, which is when nobody knows yet which machine it is.
	maxStrangersAt = 16

	// patience is how long a handshake has before its connection may have to go
	// for another one. It is enough for a machine that is far away.
	patience = 500 * time.Millisecond

	// ownFiles is how many files a node keeps for itself: those of its log and
	// its state, and the connections that it opens.
	ownFiles = 64
)

var (
	errStranger  = errors.New("it had not shown its certificate yet, and a newer connection took its place")
	errStrangers = errors.New("too many connections have not shown their certificate yet")
)

// guest is a connection that another machine opened to this node.
type guest struct {
	conn  net.Conn
	addr  string // without the port
	since time.Time
	id    NodeID // in its certificate, or None while the handshake lasts
	out   error  // why this node ended it, when it had to go for another one
}

// guests are the connections that a node holds, the oldest first, and how many it
// has room for. When there are too many, one that has shown no certificate in a
// while makes room for the new one, so whoever opens them and says nothing does
// not keep its place. One that has just come stays: when many machines connect at
// once, each would end the handshake of another, and none would get in.
type guests struct {
	held []*guest
	room int
}

// roomFor returns how many connections a node takes when its process may have that
// many files open. Each one is a file, and a node with none left cannot save what
// it has to, and stops.
func roomFor(files uint64) int {
	return int(min(maxGuests, files-min(ownFiles, files/4*3)))
}

// arrive takes a connection in, and returns the one that has to go for it, if any.
// It returns an error when there is no room for it and nobody has to go.
func (g *guests) arrive(in *guest) (*guest, error) {
	out := g.oldest(maxStrangersAt, func(o *guest) bool { return o.id == None && o.addr == in.addr })
	if out == nil && len(g.held) >= g.room {
		if out = g.oldest(1, func(o *guest) bool { return o.id == None }); out == nil {
			return nil, fmt.Errorf("this node has room for %d connections, and each of them has shown its certificate", g.room)
		}
	}
	if out != nil {
		if in.since.Sub(out.since) < patience {
			return nil, errStrangers
		}
		out.out = errStranger
		g.leave(out)
	}
	g.held = append(g.held, in)
	return out, nil
}

// shown says which peer a connection is of, when its handshake ends, and returns
// the one of that peer that has to go for it, if any.
func (g *guests) shown(in *guest, id NodeID) *guest {
	if in.out != nil {
		return nil // too late
	}
	out := g.oldest(maxGuestsOf, func(o *guest) bool { return o.id == id })
	if out != nil {
		out.out = fmt.Errorf("node %d opened %d connections after this one", id, maxGuestsOf)
		g.leave(out)
	}
	in.id = id
	return out
}

// leave is called when a connection ends.
func (g *guests) leave(o *guest) {
	if i := slices.Index(g.held, o); i >= 0 {
		g.held = slices.Delete(g.held, i, i+1)
	}
}

// oldest returns the first of those connections when there are limit of them or
// more, and nil when there are not.
func (g *guests) oldest(limit int, those func(*guest) bool) *guest {
	var first *guest
	n := 0
	for _, o := range g.held {
		if those(o) {
			if n++; first == nil {
				first = o
			}
		}
	}
	if n < limit {
		return nil
	}
	return first
}
