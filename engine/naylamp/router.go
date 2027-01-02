package naylamp

import (
	"errors"
	"fmt"
	"slices"
	"sort"

	"naylamp/engine/cluster"
	"naylamp/engine/persist"
	"naylamp/engine/vector"
)

// Router is the sans-io write coordinator: it turns a client Upsert or Delete
// into consensus traffic aimed at the right shard's leader, follows redirect
// hints, retries a bounded number of times across an election, and holds each
// operation's outcome for a one-shot Result. It owns no goroutines and no
// timers, and reads no wall clock: the caller moves every frame and advances a
// logical clock through Tick, so an operation terminates by a response, by
// exhausting its retry budget, or by timing out an unanswered attempt, never by
// wall time. A Router that is never ticked has no clock, so it never times an
// attempt out and never waits between two of them.
//
// Determinism rule: no path that emits a frame ranges a map. A target is chosen
// by slice index and a redirect hint by linear scan; each HandleMessage
// processes exactly one response and emits at most one frame, or one for each
// operation that follows a new leader, sorted by op id; and Tick collects the
// due attempts out of its pending map but sorts them by request id before
// emitting a single frame, so a seeded simulation replays a router's traffic
// identically.
type Router struct {
	id     cluster.NodeID
	shards cluster.ShardMap

	reqSeq uint64
	opSeq  uint64

	// now is the Router's logical clock, advanced only by Tick and read only to
	// stamp and time out attempts. It stays 0 until the caller first ticks, so a
	// Router nobody ticks stamps every attempt at 0 and never times one out.
	now cluster.Tick

	pending   map[uint64]pendingRef  // request id of a live attempt -> the op and leg it belongs to
	ops       map[uint64]*routeOp    // op id -> the write operation in flight
	searchOps map[uint64]*searchOp   // op id -> the search operation in flight
	results   map[uint64]RouteResult // op id -> its terminal (or exhausted) result
	onEnd     func(opID uint64)      // called when an operation gets its result, if it is not nil

	// leaders holds, for each shard, the index of the member that served last. A
	// new operation asks it first, so only the first one after a change of
	// leader is sent on.
	leaders []int

	// sent is when each request of the last minute went out, and took is how long
	// the last ones that each node answered had waited, by their kind.
	sent sends
	took map[cluster.NodeID]*[kinds]wait

	// health is the client's half of the service-health signal, or nil when it is
	// off.
	health *health

	retransmitTicks cluster.Tick // how long an attempt may go unanswered before it is sent again
	probeTicks      cluster.Tick // the longest wait between two attempts, and the one between two rounds of questions
}

// course is how a routeOp or a searchLeg goes about its shard: which target
// within the group it aims at, how many attempts remain, how many in a row
// nobody has answered, and the last retryable status that it saw, so an
// exhausted operation can report why it gave up. reqID is the request id of its
// last attempt. holdUntil parks it until a tick, when its next attempt goes
// out: an election is waited for, without a tight re-emit loop spending the
// whole retry budget at once.
type course struct {
	shard         int
	targetIdx     int
	attemptsLeft  int
	silent        int
	lastRetryable ClientStatus
	reqID         uint64
	holdUntil     cluster.Tick
	pace          pace
}

// pace spreads the attempts of an operation over the ticks that an election
// takes. A member that knows no leader answers in microseconds, so an operation
// that asked again at once would spend its whole budget before there is one. It
// asks each member once, and after that it waits before each attempt, longer
// every time. Only a hint that names a new leader is followed at once. Until
// their own timeout the followers of a lost leader go on naming it.
type pace struct {
	asked []int // the members that sent the operation on since the last wait
	named int   // the member that the last hint named, counted from one
	wait  cluster.Tick
}

// next reports how long to wait before asking a member, after another one, or
// the same, sent the operation on. Zero is not at all.
func (p *pace) next(from, to int, hinted bool, longest cluster.Tick) cluster.Tick {
	news := hinted && p.named != to+1
	if hinted {
		p.named = to + 1
	}
	p.asked = append(p.asked, from)
	if !slices.Contains(p.asked, to) && (news || p.wait == 0) {
		return 0
	}
	p.asked = p.asked[:0]
	p.wait = min(max(1, 2*p.wait), longest)
	return p.wait
}

// pendingRef correlates a response to the attempt that provoked it, by attempt
// and by leg: a search has independent legs, and a response must find its own.
// Leg -1 marks a write. emittedAt records the tick the attempt went out on, so
// that Tick can send again a frame that was lost, and silent is how many before
// it, in a row, nobody answered. target is the node the attempt was aimed at,
// so a reply with this reqID from any other node is dropped as stale and never
// resolves the operation.
type pendingRef struct {
	opID      uint64
	leg       int
	emittedAt cluster.Tick
	silent    int
	target    cluster.NodeID
}

// sends is when each request went out. The ids only go up, so the first one of
// each tick is enough. With that, the answer to an attempt that nobody waits
// for any more still says how long it took, and no attempt has to be kept for
// that.
type sends struct {
	ids   []uint64
	ticks []cluster.Tick
	last  uint64
}

// forgetTicks is for how long it is known when a request went out, and for how
// long what an answer had waited says something of the next ones.
const forgetTicks cluster.Tick = 6000

// add takes note that a request goes out.
func (s *sends) add(id uint64, now cluster.Tick) {
	s.last = id
	if n := len(s.ticks); n > 0 && s.ticks[n-1] == now {
		return
	}
	s.ids, s.ticks = append(s.ids, id), append(s.ticks, now)
	for now-s.ticks[0] > forgetTicks {
		s.ids, s.ticks = s.ids[1:], s.ticks[1:]
	}
}

// when returns the tick in which a request went out, or zero when it is not
// known.
func (s *sends) when(id uint64) cluster.Tick {
	i, found := slices.BinarySearch(s.ids, id)
	if !found {
		i--
	}
	if i < 0 || id > s.last {
		return 0
	}
	return s.ticks[i]
}

// The kinds of an answer: to a search that was served, to a write that was, and
// to any of the two that was not.
const (
	searched = iota
	written
	refused
	kinds
)

// wait is how long an attempt had waited when its answer came, and when that
// was. It is zero when there was none.
type wait struct{ long, until cluster.Tick }

// routeOp is one write operation in flight: which command, and its course.
type routeOp struct {
	op    ClientOp
	vecID uint64
	vec   []float32
	course
}

// searchLeg is one shard's fan-out of a search: its course, the neighbors it
// returned, and whether it has answered.
type searchLeg struct {
	course
	result []vector.Neighbor
	done   bool
}

// searchOp is one scatter-gather search in flight: the query, k, one leg per
// shard, and how many legs are still outstanding.
type searchOp struct {
	query     []float32
	k         int
	legs      []searchLeg
	remaining int
}

// RouteResult is an operation's outcome. Status is terminal, StatusOK or
// StatusInvalidArgument, unless Exhausted is true, in which case Status carries
// the last retryable status seen (StatusNotLeader or StatusNotReady) and the
// caller decides whether to retry the whole operation. A write OK carries the
// commit Index; a search OK carries Neighbors and leaves Index zero.
type RouteResult struct {
	Status    ClientStatus
	Index     uint64
	Neighbors []vector.Neighbor
	Exhausted bool
}

// RouterOptions tunes a coordinator's retry behavior. Its zero value is without
// the service-health signal and with the default times. The tuning fields fall
// back to their defaults when left zero.
type RouterOptions struct {
	// FirstRequest is the request id of the first attempt, and each later one
	// counts up from it. Zero begins at one.
	//
	// A response names the request it answers by that id alone. So a router that
	// takes the place of another one with the same node id, as in a client that
	// is started again, must not reuse its request ids: a late response to the
	// other would pass for an answer to an operation of this one, and a write
	// that never ran would be reported as committed. A real client begins at a
	// random number. A simulation, where one router lives through the whole run,
	// can leave it at zero.
	FirstRequest uint64
	// ServiceHealth turns on the client's half of the service-health signal: when
	// the leader does not answer, the router asks the members of the group who
	// leads, goes to the one that says that it does, and tells the others when it
	// does not hear the one that they name. The other half is the option of the
	// same name of a node. It takes both, in every node and in every client of a
	// group, because only the clients know whether they hear a leader. A node
	// whose build does not know the signal refuses what such a client sends, so
	// the nodes have to be upgraded before it.
	ServiceHealth bool
	// RetransmitTicks is how long an attempt may go unanswered before a Tick sends
	// it again, or twice as long as the last one of its kind that its target
	// served had to wait, or one that it answered after that, if that is more.
	// With ServiceHealth it is also twice as long for each attempt as for the one
	// before it. Zero uses retransmitTimeout.
	RetransmitTicks cluster.Tick
	// ProbeTicks is the longest wait between two attempts while a group has no
	// leader, and the one between two rounds of the questions of ServiceHealth.
	// For that it has to be from 10 to 25, with the default timeouts of the nodes:
	// with less, a leader with nothing wrong can lose its place, and with more a
	// mute one keeps it. Zero uses defaultProbeTicks.
	ProbeTicks cluster.Tick
}

// defaultProbeTicks is one default election timeout.
const defaultProbeTicks cluster.Tick = 10

// NewRouter builds a write coordinator over a shard map with the default
// options: without the service-health signal, and with request ids that begin
// at one, which is only right for a node id that no other router had before.
func NewRouter(id cluster.NodeID, m cluster.ShardMap) (*Router, error) {
	return NewRouterWithOptions(id, m, RouterOptions{})
}

// NewRouterWithOptions builds a coordinator with explicit retry options. The map
// is validated, and the router's own id may be neither the reserved zero nor a
// member of any group: a router that shared an id with a replica would receive
// the consensus traffic of that replica, and the replica the answers meant for
// the router, which it drops.
func NewRouterWithOptions(id cluster.NodeID, m cluster.ShardMap, opts RouterOptions) (*Router, error) {
	if err := m.Validate(); err != nil {
		return nil, err
	}
	if id == cluster.None {
		return nil, errors.New("naylamp: router id 0 is reserved")
	}
	for shard, g := range m.Groups {
		if g.Contains(id) {
			return nil, fmt.Errorf("naylamp: router id %d also serves shard %d; the router needs an identity of its own", id, shard)
		}
	}
	r := &Router{
		id:              id,
		shards:          m,
		pending:         make(map[uint64]pendingRef),
		ops:             make(map[uint64]*routeOp),
		searchOps:       make(map[uint64]*searchOp),
		results:         make(map[uint64]RouteResult),
		leaders:         make([]int, m.K()),
		took:            make(map[cluster.NodeID]*[kinds]wait),
		retransmitTicks: retransmitTimeout,
		probeTicks:      defaultProbeTicks,
	}
	for _, g := range m.Groups {
		for _, node := range g.Nodes {
			r.took[node.ID] = new([kinds]wait)
		}
	}
	if opts.ServiceHealth {
		r.health = newHealth(m)
	}
	r.NumberFrom(opts.FirstRequest)
	if opts.RetransmitTicks > 0 {
		r.retransmitTicks = opts.RetransmitTicks
	}
	if opts.ProbeTicks > 0 {
		r.probeTicks = opts.ProbeTicks
	}
	return r, nil
}

// NumberFrom makes first the request id of the next attempt, as FirstRequest does
// for a new router. It is for a router that goes on when others with its node id
// have been used beside it: the ids that come next could be of theirs. No attempt
// may be waiting for its answer then, because its id could be given again. Zero
// changes nothing.
func (r *Router) NumberFrom(first uint64) {
	if first > 0 {
		r.reqSeq = first - 1
		r.sent = sends{} // it has request ids of the ones before
		if r.health != nil {
			r.health = newHealth(r.shards) // and so has this
		}
	}
}

// running reports whether an operation has begun and has no result yet.
func (r *Router) running(opID uint64) bool {
	return r.ops[opID] != nil || r.searchOps[opID] != nil
}

// Upsert routes an add-or-replace to its shard and emits the first attempt. It
// returns the op id the caller polls Result with, the frames to send, and any
// error.
func (r *Router) Upsert(id uint64, vec []float32) (uint64, [][]byte, error) {
	if err := checkWidth(vec); err != nil {
		return 0, nil, err
	}
	return r.begin(ReqUpsert, id, vec)
}

// checkWidth refuses a vector that no node accepts and no message can carry.
func checkWidth(vec []float32) error {
	if len(vec) > persist.MaxDims {
		return fmt.Errorf("%w: %d components are over the limit of %d", ErrInvalidArgument, len(vec), persist.MaxDims)
	}
	return nil
}

// Delete routes a removal to its shard and emits the first attempt.
func (r *Router) Delete(id uint64) (uint64, [][]byte, error) {
	return r.begin(ReqDelete, id, nil)
}

// Search fans one query out to every shard, one leg each, and gathers the legs
// into a global top k once all have answered. It returns the op id to poll
// Result with, the first attempt of every leg, and any error. k must be positive
// and at most MaxNeighbors, and the query no wider than any vector can be. The
// router does not know the dimension of the group, so a replica answers any other
// bad query with StatusInvalidArgument, which retires the operation.
func (r *Router) Search(query []float32, k int) (uint64, [][]byte, error) {
	if k <= 0 {
		return 0, nil, fmt.Errorf("%w: k must be positive, got %d", ErrInvalidArgument, k)
	}
	if k > MaxNeighbors {
		return 0, nil, fmt.Errorf("%w: k %d is over the limit of %d", ErrInvalidArgument, k, MaxNeighbors)
	}
	if err := checkWidth(query); err != nil {
		return 0, nil, err
	}
	r.opSeq++
	opID := r.opSeq
	o := &searchOp{
		query:     query,
		k:         k,
		legs:      make([]searchLeg, r.shards.K()),
		remaining: r.shards.K(),
	}
	for i := range o.legs {
		o.legs[i].course = r.newCourse(i)
	}
	r.searchOps[opID] = o
	// The first attempt of every leg goes out in a fixed order, shard 0 to K-1,
	// so a seeded run replays the fan-out identically.
	var out [][]byte
	for i := range o.legs {
		frames, err := r.emitLegAttempt(opID, o, i)
		if err != nil {
			return 0, nil, err
		}
		out = append(out, frames...)
	}
	return opID, out, nil
}

// newCourse is the course of an operation that begins: it aims at the member
// that served last. The retry budget is three attempts for each member of the
// shard's group. Spread as pace says, they are enough to ride out one election
// without permitting an infinite loop.
func (r *Router) newCourse(shard int) course {
	return course{shard: shard, targetIdx: r.leaders[shard], attemptsLeft: 3 * len(r.shards.Groups[shard].Nodes)}
}

// begin registers a write operation and emits its first attempt.
func (r *Router) begin(op ClientOp, id uint64, vec []float32) (uint64, [][]byte, error) {
	r.opSeq++
	opID := r.opSeq
	o := &routeOp{op: op, vecID: id, vec: vec, course: r.newCourse(r.shards.ShardFor(id))}
	r.ops[opID] = o
	frames, err := r.emitAttempt(opID, o)
	if err != nil {
		return 0, nil, err
	}
	return opID, frames, nil
}

// end records the result of an operation, which is not in flight any more.
func (r *Router) end(opID uint64, res RouteResult) {
	r.results[opID] = res
	delete(r.ops, opID)
	delete(r.searchOps, opID)
	if r.onEnd != nil {
		r.onEnd(opID)
	}
}

// drop ends an operation that nobody waits for any more. It is not sent again,
// and it leaves no result. The groups that had not answered it are asked who
// leads for some time more.
func (r *Router) drop(opID uint64) {
	if o := r.ops[opID]; o != nil {
		delete(r.pending, o.reqID)
		delete(r.ops, opID)
		r.askOn(o.shard)
	}
	if o := r.searchOps[opID]; o != nil {
		delete(r.searchOps, opID)
		for _, leg := range o.legs {
			if !leg.done {
				delete(r.pending, leg.reqID)
				r.askOn(leg.shard)
			}
		}
	}
}

// attempt registers the next attempt of a course and returns its request id.
func (r *Router) attempt(c *course, ref pendingRef) uint64 {
	r.reqSeq++
	c.reqID = r.reqSeq
	c.attemptsLeft--
	ref.emittedAt, ref.silent = r.now, c.silent
	c.silent++ // until somebody answers it
	r.pending[c.reqID] = ref
	r.sent.add(c.reqID, r.now)
	if r.health != nil {
		_, m := r.health.of(ref.target)
		m.goes(r.now, r.probeTicks)
	}
	return c.reqID
}

// emitAttempt sends the op's current attempt to its current target, or retires
// the op as exhausted when the retry budget is spent. It emits at most one
// frame. A retired op keeps the last retryable status it saw, so the caller
// learns whether the shard had no leader (NotLeader) or a young one (NotReady).
func (r *Router) emitAttempt(opID uint64, o *routeOp) ([][]byte, error) {
	if o.attemptsLeft == 0 {
		r.end(opID, RouteResult{Status: o.lastRetryable, Exhausted: true})
		return nil, nil
	}
	group := r.shards.Groups[o.shard].Nodes
	target := group[o.targetIdx].ID
	reqID := r.attempt(&o.course, pendingRef{opID: opID, leg: -1, target: target})
	// A write coordinator only carries upsert and delete, so the record id
	// always travels and k stays zero; a delete leaves Vec nil, which the codec
	// requires of it.
	frame, err := EncodeClientRequest(r.id, target, ClientRequest{Op: o.op, ReqID: reqID, ID: o.vecID, Vec: o.vec, Heard: r.saysHeard(target)})
	if err != nil {
		return nil, err
	}
	return [][]byte{frame}, nil
}

// emitLegAttempt sends one leg's current attempt to its current target, or
// retires the whole operation as exhausted when that leg's budget is spent. It
// emits at most one frame. When a leg exhausts, the sibling legs' pending
// entries are deliberately not cleaned: their late replies land on the stale
// path (op absent -> nil, nil), which is already deterministic.
func (r *Router) emitLegAttempt(opID uint64, o *searchOp, leg int) ([][]byte, error) {
	lg := &o.legs[leg]
	if lg.attemptsLeft == 0 {
		r.end(opID, RouteResult{Status: lg.lastRetryable, Exhausted: true})
		return nil, nil
	}
	group := r.shards.Groups[lg.shard].Nodes
	target := group[lg.targetIdx].ID
	reqID := r.attempt(&lg.course, pendingRef{opID: opID, leg: leg, target: target})
	k := uint32(o.k) //nolint:gosec // Search bounds k by MaxNeighbors
	frame, err := EncodeClientRequest(r.id, target, ClientRequest{Op: ReqSearch, ReqID: reqID, K: k, Vec: o.query, Heard: r.saysHeard(target)})
	if err != nil {
		return nil, err
	}
	return [][]byte{frame}, nil
}

// retransmitTimeout is how many ticks an attempt may go unanswered before Tick
// resends it. It sits above a full randomized election window (raft resets its
// election in [ElectionTicks, 2*ElectionTicks), 10 to 20 ticks by default), so
// a retransmit does not fire while a leader is merely being elected, yet it is
// short enough to recover a dropped frame within a couple of election cycles.
const retransmitTimeout cluster.Tick = 50

// waited reports whether an attempt has waited for its answer for long enough
// to be sent again. A node takes the requests in the order in which they
// arrive, so with a lot of them each one waits for its turn. Sent again, it is
// one more, and the next ones wait for longer. So an attempt waits for twice as
// long as the last one of its kind that its target served had to. Another one
// that it answered after that counts too, when it took longer: the next ones
// wait behind the same others.
func (r *Router) waited(ref pendingRef) bool {
	took, own, enough := r.took[ref.target], searched, r.patience(ref)
	if ref.leg < 0 {
		own = written
	}
	for _, last := range took {
		if r.now-last.until <= forgetTicks && last.until >= took[own].until {
			enough = max(enough, 2*last.long)
		}
	}
	return r.now-ref.emittedAt >= enough
}

// learns takes note of how long an attempt had waited for an answer. One that
// was sent again since, or whose operation ended, says it too.
func (r *Router) learns(from cluster.NodeID, resp ClientResponse) {
	took, at := r.took[from], r.sent.when(resp.ReqID)
	if took == nil || at == 0 || r.now-at > forgetTicks {
		return
	}
	kind := refused
	if resp.Status == StatusOK {
		kind = searched
		if resp.Index > 0 {
			kind = written
		}
	}
	took[kind] = wait{long: r.now - at, until: r.now}
}

// Tick advances the logical clock of the Router to now, and sends again every
// live attempt that has waited for its answer for long enough (see waited). now
// only advances. A retransmission takes the same path as a retryable response,
// emitAttempt for a write and emitLegAttempt for a search leg, so it spends one
// attempt of the budget and retires the operation as exhausted on the last one.
// The request id of the attempt that it takes the place of is consumed, so at
// most one reply ever resolves the operation.
//
// The clock is the argument, never time.Now, so a seeded simulation replays
// the same retransmissions. The attempts that are due are collected from
// r.pending and sorted by request id before any is sent, so nothing depends
// on the order of a map.
func (r *Router) Tick(now cluster.Tick) ([][]byte, error) {
	r.now = now
	var out [][]byte

	// First, send again the attempts that are due. Ranging r.pending only
	// collects their request ids, and the loop that emits walks the
	// sorted slice.
	var due []uint64
	for reqID, ref := range r.pending {
		if r.waited(ref) {
			due = append(due, reqID)
		}
	}
	slices.Sort(due)
	for _, reqID := range due {
		// Every one is still pending: resending an attempt adds entries to the
		// map and removes only its own.
		ref := r.pending[reqID]
		// Consume the timed-out attempt before re-emitting, exactly as the
		// response path deletes the old request id before emitAttempt hands out a
		// fresh one. A late reply for this id now lands on the stale path.
		delete(r.pending, reqID)
		frames, err := r.retransmit(ref)
		if err != nil {
			return nil, err
		}
		out = append(out, frames...)
	}

	// Then, send the next attempt of the parked operations whose hold has
	// elapsed. A tick with nothing due emits nothing.
	frames, err := r.releaseHeld(now)
	if err != nil {
		return nil, err
	}
	out = append(out, frames...)

	// Last, ask who leads in the groups whose leader does not answer.
	frames, err = r.askWhoLeads()
	if err != nil {
		return nil, err
	}
	return append(out, frames...), nil
}

// releaseHeld sends the next attempt of every parked operation whose hold has
// elapsed, to the member that was chosen when it was parked. Writes are gathered
// and emitted in op-id order and search legs in (op-id, leg) order, so no
// emitting path ranges a map for its order and a seeded run replays the attempts
// identically.
func (r *Router) releaseHeld(now cluster.Tick) ([][]byte, error) {
	var out [][]byte

	var writeIDs []uint64
	for opID, o := range r.ops {
		if o.holdUntil != 0 && now >= o.holdUntil {
			writeIDs = append(writeIDs, opID)
		}
	}
	slices.Sort(writeIDs)
	for _, opID := range writeIDs {
		o := r.ops[opID]
		o.holdUntil = 0
		frames, err := r.emitAttempt(opID, o)
		if err != nil {
			return nil, err
		}
		out = append(out, frames...)
	}

	type heldLeg struct {
		opID uint64
		leg  int
	}
	var legs []heldLeg
	for opID, o := range r.searchOps {
		for i := range o.legs {
			if o.legs[i].holdUntil != 0 && now >= o.legs[i].holdUntil {
				legs = append(legs, heldLeg{opID: opID, leg: i})
			}
		}
	}
	sort.Slice(legs, func(i, j int) bool {
		if legs[i].opID != legs[j].opID {
			return legs[i].opID < legs[j].opID
		}
		return legs[i].leg < legs[j].leg
	})
	for _, hl := range legs {
		o := r.searchOps[hl.opID]
		if o == nil {
			// A prior held leg of this same op already retired the whole search
			// (its budget was spent), so this sibling leg has nothing left to
			// probe. Skip it, the same way the retransmit path drops a leg whose
			// op is already gone.
			continue
		}
		lg := &o.legs[hl.leg]
		lg.holdUntil = 0
		frames, err := r.emitLegAttempt(hl.opID, o, hl.leg)
		if err != nil {
			return nil, err
		}
		out = append(out, frames...)
	}
	return out, nil
}

// retransmit re-emits one timed-out attempt down the same path a retryable
// response would: emitAttempt for a write, emitLegAttempt for a search leg. If
// the operation was already retired, by a terminal reply or by a sibling leg's
// exhaust, there is nothing to resend and the orphaned entry, already deleted by
// the caller, simply stays gone.
func (r *Router) retransmit(ref pendingRef) ([][]byte, error) {
	if ref.leg < 0 {
		o, ok := r.ops[ref.opID]
		if !ok {
			return nil, nil
		}
		return r.emitAttempt(ref.opID, o)
	}
	o, ok := r.searchOps[ref.opID]
	if !ok {
		return nil, nil
	}
	return r.emitLegAttempt(ref.opID, o, ref.leg)
}

// HandleMessage processes one response frame and re-emits or retires the
// operation it belongs to.
func (r *Router) HandleMessage(data []byte) ([][]byte, error) {
	env, err := cluster.DecodeMessage(data)
	if err != nil {
		return nil, err
	}
	return r.HandleEnvelope(env)
}

// HandleEnvelope handles one already decoded response envelope. The RouterHost
// decodes to check who sent it and calls this, so the frame is parsed once
// rather than once per layer. What no replica answers gives a refusal, and the
// attempt that it names stays live, so Tick sends it again.
func (r *Router) HandleEnvelope(env cluster.Envelope) ([][]byte, error) {
	if env.Kind != ClientRespKind {
		return nil, refuse("a router takes no frame of kind %d", env.Kind)
	}
	resp, err := DecodeClientResponse(env)
	if err != nil {
		return nil, refusal{err}
	}
	r.hears(env.From, resp)
	if resp.Status == StatusLeader {
		return r.handleLeader(env.From, resp)
	}

	// A response resolves an operation only when it comes from the node the
	// live attempt was aimed at. A frame with our reqID from any other node is
	// the late answer of a replica the operation has moved on from. It is
	// dropped, and the attempt stays live for its real target. A late answer to
	// an earlier router can come from the right node, so only the reqID tells
	// it apart: see RouterOptions.FirstRequest.
	//
	// With no live request under that id, it is a late or duplicate reply to an
	// attempt that was sent again, or to a leg of a search that ended with another
	// one. It says how long it took, and does nothing else. An OK does not end the
	// operation either: the attempt that took the place of that one can still be
	// on its way, and it would be applied after the caller had its result, over a
	// newer write.
	ref, live := r.pending[resp.ReqID]
	if live && env.From != ref.target {
		return nil, nil
	}
	// A write is acknowledged with the log index it committed under, and a
	// search is answered with neighbors and a zero index. An OK that breaks this
	// answers something else.
	if write := ref.leg < 0; live && resp.Status == StatusOK && write != (resp.Index > 0) {
		return nil, refuse("an OK with index %d, and the request is a write: %t", resp.Index, write)
	}
	r.learns(env.From, resp)
	if !live {
		return nil, nil
	}
	delete(r.pending, resp.ReqID)
	if ref.leg < 0 {
		return r.handleWriteResponse(ref.opID, resp)
	}
	return r.handleSearchResponse(ref.opID, ref.leg, resp)
}

// handleWriteResponse advances or completes one write: OK records the commit
// index and retires the op, InvalidArgument is terminal, and a retryable status
// re-emits after following any usable redirect hint.
func (r *Router) handleWriteResponse(opID uint64, resp ClientResponse) ([][]byte, error) {
	o, ok := r.ops[opID]
	if !ok {
		return nil, nil
	}
	switch resp.Status {
	case StatusOK:
		r.leaders[o.shard] = o.targetIdx
		r.end(opID, RouteResult{Status: StatusOK, Index: resp.Index})
		return nil, nil
	case StatusInvalidArgument:
		r.end(opID, RouteResult{Status: StatusInvalidArgument})
		return nil, nil
	case StatusNotLeader:
		o.lastRetryable = StatusNotLeader
		if r.redirect(&o.course, resp.Leader) {
			return nil, nil
		}
		return r.emitAttempt(opID, o)
	case StatusNotReady:
		o.lastRetryable = StatusNotReady
		// The leader exists but has no commit in its term yet; the same target
		// just needs another try.
		if r.hold(&o.course, o.targetIdx, true) {
			return nil, nil
		}
		return r.emitAttempt(opID, o)
	default:
		// DecodeClientResponse already rejects an unknown status, so this is
		// unreachable; it keeps the switch total.
		return nil, fmt.Errorf("naylamp: router got an unknown status %d", resp.Status)
	}
}

// hold parks an operation, or a leg of one, with attempts left when it is too
// soon to ask its target, after the one at index from sent it on. Tick sends
// the attempt when the wait is over.
func (r *Router) hold(c *course, from int, hinted bool) bool {
	c.silent = 0 // that one answered
	if r.now == 0 || c.attemptsLeft == 0 {
		return false
	}
	wait := c.pace.next(from, c.targetIdx, hinted, r.probeTicks)
	if wait == 0 {
		return false
	}
	c.holdUntil = r.now + wait
	return true
}

// redirect aims an operation, or a leg of one, past a NotLeader, and reports
// whether it is parked until it is time for its next attempt. Any usable hint
// is obeyed, and a hintless answer moves on to the next member.
func (r *Router) redirect(c *course, hint cluster.NodeID) (parked bool) {
	from, group := c.targetIdx, r.shards.Groups[c.shard].Nodes
	pos, hinted := groupIndex(group, hint)
	if !hinted {
		// No usable hint: zero means the replica knows no leader, and an id
		// outside the group cannot be obeyed.
		pos = (from + 1) % len(group)
	}
	c.targetIdx = pos
	return r.hold(c, from, hinted)
}

// handleSearchResponse advances or completes one leg of a search. A leg's OK
// carries its neighbors, and an empty list is legitimate because a shard may
// hold no data for the query; the last leg to answer merges every leg's list,
// indexed by shard for a deterministic order, into the global top k. An
// InvalidArgument from any leg retires the whole operation, and a retryable
// status re-emits that leg alone.
func (r *Router) handleSearchResponse(opID uint64, leg int, resp ClientResponse) ([][]byte, error) {
	o, ok := r.searchOps[opID]
	if !ok {
		return nil, nil
	}
	lg := &o.legs[leg]
	switch resp.Status {
	case StatusOK:
		r.leaders[lg.shard] = lg.targetIdx
		lg.result = resp.Neighbors
		if !lg.done {
			lg.done = true
			o.remaining--
		}
		if o.remaining == 0 {
			lists := make([][]vector.Neighbor, len(o.legs))
			for i := range o.legs {
				lists[o.legs[i].shard] = o.legs[i].result
			}
			r.end(opID, RouteResult{Status: StatusOK, Neighbors: mergeTopK(lists, o.k)})
		}
		return nil, nil
	case StatusInvalidArgument:
		r.end(opID, RouteResult{Status: StatusInvalidArgument})
		return nil, nil
	case StatusNotLeader:
		lg.lastRetryable = StatusNotLeader
		if r.redirect(&lg.course, resp.Leader) {
			return nil, nil
		}
		return r.emitLegAttempt(opID, o, leg)
	case StatusNotReady:
		lg.lastRetryable = StatusNotReady
		if r.hold(&lg.course, lg.targetIdx, true) {
			return nil, nil
		}
		return r.emitLegAttempt(opID, o, leg)
	default:
		return nil, fmt.Errorf("naylamp: router got an unknown status %d", resp.Status)
	}
}

// Result reports an operation's outcome once, then forgets it, exactly like
// ReadServable on a node: an unknown or still-pending op returns false.
func (r *Router) Result(opID uint64) (RouteResult, bool) {
	res, ok := r.results[opID]
	if !ok {
		return RouteResult{}, false
	}
	delete(r.results, opID)
	return res, true
}

// groupIndex returns the position of id in a group and whether it is a member.
// It is a linear scan, not a map lookup: groups are tiny and the emission path
// must stay free of map ranges for determinism. The reserved zero id, which is
// the hint of a replica that knows no leader, is a member of no group.
func groupIndex(nodes []cluster.NodeAddr, id cluster.NodeID) (int, bool) {
	for i := range nodes {
		if nodes[i].ID == id {
			return i, true
		}
	}
	return 0, false
}
