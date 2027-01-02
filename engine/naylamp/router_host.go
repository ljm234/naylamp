package naylamp

import (
	"context"
	"errors"
	"sync"

	"naylamp/engine/cluster"
)

// RouterHost serializes a Router so a concurrent transport can drive it. Under
// TCP the inbound handler runs on a reader goroutine per connection, and the
// Router holds no lock of its own, so every entry point here takes one mutex,
// exactly as Host does for a Node.
//
// The caller waits for an outcome with Wait, under a deadline of its own, and
// issues a new operation when it expires, because Wait ends the one before. A
// simulation, which has one goroutine, asks with Result instead. A lost message
// is sent again only if the caller also drives Tick.
//
// The failure taxonomy mirrors Host. ErrInvalidArgument propagates clean, a
// caller mistake that left the router untouched. A frame that cannot be used is
// refused and counted. Any other error out of the router can only be a bug of
// this process, so the first such error poisons the host sticky and every later
// call returns it.
type RouterHost struct {
	router *Router
	tr     cluster.Transport

	mu      sync.Mutex
	err     error // first fatal error; once set the RouterHost is poisoned
	refused Refused
	waiting map[uint64]*waiters // op id -> the callers that wait for that operation
}

// waiters is how many callers wait for an operation, and what is closed when it
// ends.
type waiters struct {
	count int
	done  chan struct{}
}

// errRouterHostClosed poisons a closed RouterHost so a late inbound frame is
// dropped instead of touching a released transport.
var errRouterHostClosed = errors.New("naylamp: router host is closed")

// NewRouterHost wraps a Router and binds a transport to it. bind receives the
// host's inbound handler and returns the transport built with it, which closes
// the window where a frame could arrive before the wiring exists. A nil router,
// a nil bind, or a nil transport from bind is an error.
func NewRouterHost(router *Router, bind func(cluster.Handler) cluster.Transport) (*RouterHost, error) {
	if router == nil {
		return nil, errors.New("naylamp: router host needs a router")
	}
	if bind == nil {
		return nil, errors.New("naylamp: router host needs a bind function")
	}
	rh := &RouterHost{router: router, waiting: make(map[uint64]*waiters)}
	router.onEnd = rh.wakeLocked
	// The lock is held across bind so a transport whose reader goroutines start
	// delivering immediately blocks in deliver until the wiring below
	// completes, instead of racing a nil send path. bind must not invoke the
	// handler on the calling goroutine.
	rh.mu.Lock()
	rh.tr = bind(rh.deliver)
	tr := rh.tr
	rh.mu.Unlock()
	if tr == nil {
		return nil, errors.New("naylamp: bind returned a nil transport")
	}
	return rh, nil
}

// deliver reads a frame and compares the authenticated id with the declared
// one, as Host.deliver does; see that comment for why a frame that is refused
// does not poison the host.
//
// Router.HandleMessage resolves an operation only when the From of the response
// is the node the live attempt was aimed at. With this check, nobody else can
// meet that rule by writing the id of the target in a frame.
func (rh *RouterHost) deliver(from cluster.NodeID, data []byte) {
	rh.mu.Lock()
	if rh.err != nil {
		rh.mu.Unlock()
		return
	}
	env, err := readFrame(from, data)
	var out [][]byte
	if err == nil {
		out, err = rh.router.HandleEnvelope(env)
	}
	if rh.refused.takes(from, err) {
		rh.mu.Unlock()
		return
	}
	if err != nil {
		rh.stopLocked(err)
		rh.mu.Unlock()
		return
	}
	routed := rh.routeLocked(out)
	rh.mu.Unlock()
	sendRouted(rh.tr, routed)
}

// routeLocked routes the frames the Router produced, poisoning the host on an
// undecodable one, which is our own bug. The caller must hold the mutex and
// send the returned frames with sendRouted after releasing it: exactly as on
// Host, network sends never run inside the critical section, or one dead peer
// wedges the whole gateway behind its socket. A Send error is ignored: losing
// a frame is normal and the caller's deadline is the recovery.
func (rh *RouterHost) routeLocked(frames [][]byte) []outFrame {
	routed, err := routeFrames(frames, "router host")
	if err != nil {
		rh.stopLocked(err)
	}
	return routed
}

// stopLocked poisons the host, and wakes everybody who waits for an operation.
func (rh *RouterHost) stopLocked(err error) {
	rh.err = err
	for opID := range rh.waiting {
		rh.wakeLocked(opID)
	}
}

// wakeLocked wakes the ones who wait for an operation, if there are any.
func (rh *RouterHost) wakeLocked(opID uint64) {
	if w := rh.waiting[opID]; w != nil {
		close(w.done)
		delete(rh.waiting, opID)
	}
}

// Tick advances the Router's logical clock to now and dispatches whatever
// retransmissions fall out. It mirrors Host.Tick: a poisoned host does nothing,
// and a fatal error out of the router poisons the host. The caller feeds the
// fabric's clock here, the same tick that drives the nodes, so a Router that is
// never ticked never times an attempt out.
func (rh *RouterHost) Tick(now cluster.Tick) error {
	rh.mu.Lock()
	if rh.err != nil {
		rh.mu.Unlock()
		return rh.err
	}
	out, err := rh.router.Tick(now)
	if err != nil {
		rh.stopLocked(err)
		rh.mu.Unlock()
		return err
	}
	routed := rh.routeLocked(out)
	err = rh.err // the poison routing may have set, read before the unlock
	rh.mu.Unlock()
	sendRouted(rh.tr, routed)
	return err
}

// Upsert routes a write through the router and dispatches its first attempt,
// returning the op id to ask Wait or Result about. ErrInvalidArgument propagates
// unchanged; any other router error poisons the host.
func (rh *RouterHost) Upsert(id uint64, vec []float32) (uint64, error) {
	return rh.start(func() (uint64, [][]byte, error) { return rh.router.Upsert(id, vec) })
}

// Delete routes a removal through the router and dispatches its first attempt.
func (rh *RouterHost) Delete(id uint64) (uint64, error) {
	return rh.start(func() (uint64, [][]byte, error) { return rh.router.Delete(id) })
}

// Search fans a query out through the router and dispatches every leg's first
// attempt. A non-positive or oversized k comes back as ErrInvalidArgument,
// clean; any other router error poisons the host.
func (rh *RouterHost) Search(query []float32, k int) (uint64, error) {
	return rh.start(func() (uint64, [][]byte, error) { return rh.router.Search(query, k) })
}

// start begins an operation and sends its first attempts.
func (rh *RouterHost) start(op func() (uint64, [][]byte, error)) (uint64, error) {
	rh.mu.Lock()
	if err := rh.err; err != nil {
		rh.mu.Unlock()
		return 0, err
	}
	opID, out, err := op()
	if err != nil {
		if !errors.Is(err, ErrInvalidArgument) {
			rh.stopLocked(err)
		}
		rh.mu.Unlock()
		return 0, err
	}
	routed := rh.routeLocked(out)
	err = rh.err
	rh.mu.Unlock()
	sendRouted(rh.tr, routed)
	if err != nil {
		return 0, err
	}
	return opID, nil
}

// Result reports an operation's outcome once, forgetting it. A poisoned host
// returns the zero result and false; the caller tells the two apart with Err.
func (rh *RouterHost) Result(opID uint64) (RouteResult, bool) {
	rh.mu.Lock()
	defer rh.mu.Unlock()
	if rh.err != nil {
		return RouteResult{}, false
	}
	return rh.router.Result(opID)
}

// Wait is Result for a caller that has nothing else to do until the operation
// ends. It returns as soon as that happens, or without a result when ctx ends
// first or the host is poisoned. When several callers wait for one operation, one
// of them gets its result.
//
// An operation that nobody waits for any more, because every ctx ended, is not
// sent again. Otherwise a write could go out after a newer one of the same
// caller, and replace it. What it had sent by then can still arrive.
func (rh *RouterHost) Wait(ctx context.Context, opID uint64) (RouteResult, bool) {
	var w *waiters
	rh.mu.Lock()
	if rh.err == nil && rh.router.running(opID) {
		if w = rh.waiting[opID]; w == nil {
			w = &waiters{done: make(chan struct{})}
			rh.waiting[opID] = w
		}
		w.count++
	}
	rh.mu.Unlock()
	if w != nil {
		select {
		case <-w.done:
		case <-ctx.Done():
			rh.leave(opID)
		}
	}
	return rh.Result(opID)
}

// leave is for a caller that waits no more for an operation. The last one drops
// it, unless it has just ended.
func (rh *RouterHost) leave(opID uint64) {
	rh.mu.Lock()
	defer rh.mu.Unlock()
	w := rh.waiting[opID]
	if w == nil {
		return
	}
	if w.count--; w.count == 0 {
		delete(rh.waiting, opID)
		rh.router.drop(opID)
	}
}

// NumberFrom is Router.NumberFrom.
func (rh *RouterHost) NumberFrom(first uint64) {
	rh.mu.Lock()
	defer rh.mu.Unlock()
	rh.router.NumberFrom(first)
}

// Err returns the sticky poison error, or nil if the host is healthy.
func (rh *RouterHost) Err() error {
	rh.mu.Lock()
	defer rh.mu.Unlock()
	return rh.err
}

// Refused is for a RouterHost what Host.Refused is for a Host.
func (rh *RouterHost) Refused() Refused {
	rh.mu.Lock()
	defer rh.mu.Unlock()
	return rh.refused
}

// Close marks the host closed so late frames drop, then closes the transport
// outside the lock. There is no node to release. It runs regardless of poison
// so resources are always freed.
func (rh *RouterHost) Close() error {
	rh.mu.Lock()
	if rh.err == nil {
		rh.stopLocked(errRouterHostClosed)
	}
	tr := rh.tr
	rh.mu.Unlock()
	// Outside the lock on purpose: a reader blocked in deliver waiting for this
	// mutex must be able to finish, or a close that joins its readers would
	// deadlock against it.
	_ = tr.Close()
	return nil
}
