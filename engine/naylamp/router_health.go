package naylamp

import (
	"maps"
	"slices"

	"naylamp/engine/cluster"
)

// A client with the service-health signal on asks the members of a group who
// leads when its leader does not answer. Each of them answers as soon as it
// gets to it, because that takes no round of the group and no write to its log,
// so a leader whose writes wait for the others is not taken for one that is
// gone. The operations go to the one that says that it leads. When the others
// name one that does not answer, the client tells them that it does not hear
// it, and they pass it on to that leader, which gives up its place unless some
// other client hears it (see raft.Options).

// missedRounds is how many rounds of questions that another member answered a
// member can miss before the client says that it does not hear it.
//
// A round that nobody answers says nothing of any of them, because it can be
// the client's own link that is down. When the link is back, the connections
// are not back at the same time. TCP sends again what was lost after a wait
// that doubles each time, so one of them can take as long as the link was down.
// That is why a member can miss as many rounds more as fit in the time in which
// nobody answered, up to longestSilence. By then the transport has closed the
// connection and opens another (see cluster.TCPTransport).
const (
	missedRounds   = 3
	longestSilence = 50
)

// longestWait is how many times RetransmitTicks an attempt waits at most for a
// target that is there and takes long.
const longestWait = 4

// health is what a client knows of the groups, one watch for each shard, and
// where each node is in them.
type health struct {
	groups []watch
	places map[cluster.NodeID]place
}

type place struct{ shard, member int }

// watch is what is known of one group, whose members are in the order of the
// group. While asking is set, and an operation waits, they are asked who leads,
// in rounds, until one of them says that it does.
type watch struct {
	members []member
	asking  bool
	asked   cluster.Tick // when the last round went out, or zero
	began   cluster.Tick // when the first one did, since somebody waits, or zero
	silent  cluster.Tick // when the first round went out that nobody has answered, or zero
	longest int          // the most rounds that have gone by like that since a member led
}

// member is what is known of one node.
type member struct {
	heard    cluster.Tick   // when its last answer came, or zero
	after    uint64         // the request id of the last attempt that had gone out by then
	names    cluster.NodeID // the leader that its last answer named, or zero
	asked    cluster.Tick   // when the last question that it answered went out, or zero
	answered bool           // whether it has answered since the last round
	missed   int            // the rounds that another one answered since it last did
}

func newHealth(m cluster.ShardMap) *health {
	h := &health{groups: make([]watch, m.K()), places: make(map[cluster.NodeID]place)}
	for shard, g := range m.Groups {
		h.groups[shard].members = make([]member, len(g.Nodes))
		for i, node := range g.Nodes {
			h.places[node.ID] = place{shard, i}
		}
	}
	return h
}

// of returns what is known of a node, and of its group.
func (h *health) of(id cluster.NodeID) (*watch, *member) {
	p, ok := h.places[id]
	if !ok {
		return nil, nil
	}
	w := &h.groups[p.shard]
	return w, &w.members[p.member]
}

// begin starts the rounds of questions, with nothing known of who answers them.
func (w *watch) begin() {
	w.asking, w.began = true, 0
	for i := range w.members {
		w.members[i].answered, w.members[i].missed = false, 0
	}
}

// quiet takes note that nobody answered from the beginning of the silence until
// a tick. The time in which no operation waited counts too, because the client
// cannot know whether its link was back by then.
func (w *watch) quiet(until, every cluster.Tick) {
	w.longest = max(w.longest, int((until-w.silent)/every)) //nolint:gosec // rounds
}

// count ends a round, of the ones that go out every so many ticks: it takes
// note of who did not answer it, or that nobody did.
func (w *watch) count(now, every cluster.Tick) {
	if !slices.ContainsFunc(w.members, func(m member) bool { return m.answered }) {
		w.quiet(now, every)
		return
	}
	for i := range w.members {
		m := &w.members[i]
		m.missed++
		if m.answered {
			m.missed = 0
		}
		m.answered = false
	}
}

// lost reports whether a node has missed so many rounds that the client says
// that it does not hear it.
func (h *health) lost(id cluster.NodeID) bool {
	w, m := h.of(id)
	return m != nil && m.missed >= missedRounds+min(w.longest, longestSilence)
}

// hears takes note of an answer that came from a node, whatever it is to. It
// ends a silence when what it answers was sent after that began, and not when
// it was on its way already.
func (r *Router) hears(from cluster.NodeID, resp ClientResponse) {
	if r.health == nil {
		return
	}
	w, m := r.health.of(from)
	if m == nil {
		return
	}
	m.heard, m.after, m.names, m.answered = r.now, r.reqSeq, resp.Leader, true
	sent := r.pending[resp.ReqID].emittedAt
	if resp.Status == StatusLeader {
		sent = cluster.Tick(resp.ReqID)
	}
	if w.silent != 0 && sent >= w.silent && sent <= r.now {
		w.quiet(sent, r.probeTicks)
		w.silent = 0
	}
}

// saysHeard reports whether a request tells its target that this client hears
// it: when an answer of that node came less than RetransmitTicks ago, and it
// was not asked who leads after that.
func (r *Router) saysHeard(id cluster.NodeID) bool {
	if r.health == nil {
		return false
	}
	w, m := r.health.of(id)
	return m.heard != 0 && m.heard >= w.asked && r.now-m.heard < r.retransmitTicks
}

// waited reports whether an attempt has waited long enough to be sent again,
// which is for RetransmitTicks. When something else has come from its target
// since it was sent, that node is there and takes long, so the first attempt of
// an operation waits for twice as long, and the ones after it for longestWait
// times. In either case, when it has waited for half of RetransmitTicks and
// there was no question in that time, the members of the group are asked who
// leads, whatever else has come from the target. A leader that takes long hears
// that way that this client hears it, as often as it needs to stay (see
// NoteHeard of raft.Raft).
func (r *Router) waited(reqID uint64, ref pendingRef) bool {
	enough := r.retransmitTicks
	if r.health != nil {
		w, m := r.health.of(ref.target)
		if m.after >= reqID {
			enough *= min(2*ref.nth, longestWait)
		}
		if since := max(ref.emittedAt, w.asked); !w.asking && 2*(r.now-since) >= r.retransmitTicks {
			w.begin()
		}
	}
	return r.now-ref.emittedAt >= enough
}

// askWhoLeads sends the round of questions that is due in each group, one every
// ProbeTicks. A member that named another one as the leader is told when this
// client does not hear that one.
func (r *Router) askWhoLeads() ([][]byte, error) {
	if r.health == nil {
		return nil, nil
	}
	var out [][]byte
	for shard := range r.health.groups {
		w := &r.health.groups[shard]
		if !w.asking || w.began != 0 && r.now < w.asked+r.probeTicks {
			continue
		}
		if !r.waiting(shard) {
			w.begin() // who answered is old news when somebody waits again
			continue
		}
		if w.began == 0 {
			w.began = r.now
		} else {
			w.count(r.now, r.probeTicks)
		}
		for i, node := range r.shards.Groups[shard].Nodes {
			req := ClientRequest{Op: ReqLeader, ReqID: uint64(r.now), Heard: r.saysHeard(node.ID)}
			if names := w.members[i].names; names != node.ID && r.health.lost(names) {
				req.ID = uint64(names)
			}
			frame, err := EncodeClientRequest(r.id, node.ID, req)
			if err != nil {
				return nil, err
			}
			out = append(out, frame)
		}
		w.asked = r.now
		if w.silent == 0 {
			w.silent = r.now
		}
	}
	return out, nil
}

// waiting reports whether an operation waits for the group of a shard.
func (r *Router) waiting(shard int) bool {
	for _, o := range r.ops {
		if o.shard == shard {
			return true
		}
	}
	for _, o := range r.searchOps {
		if !o.legs[shard].done {
			return true
		}
	}
	return false
}

// handleLeader is for the answer of a member to who leads. When it is that one,
// the operations that wait for its group follow it, in the order of their ids,
// and nobody is asked any more.
func (r *Router) handleLeader(from cluster.NodeID, resp ClientResponse) ([][]byte, error) {
	if r.health == nil {
		return nil, nil
	}
	// An answer to a question of before says nothing of now. That can be one of a
	// client that had this id earlier, or of this one when somebody else led.
	w, m := r.health.of(from)
	asked := cluster.Tick(resp.ReqID)
	if m == nil || !w.asking || w.began == 0 || asked < w.began || asked > w.asked {
		return nil, nil
	}
	// When it did not answer the question before this one, what was sent to it
	// before this one can be lost too.
	lost := cluster.Tick(0)
	if asked > w.began && asked > m.asked+r.probeTicks {
		lost = asked
	}
	m.asked = max(m.asked, asked)
	if resp.Leader != from {
		return nil, nil
	}
	w.asking, w.longest = false, 0
	p := r.health.places[from]
	r.leaders[p.shard] = p.member
	var out [][]byte
	for _, opID := range slices.Sorted(maps.Keys(r.ops)) {
		if o := r.ops[opID]; o.shard == p.shard && r.follows(&o.course, lost) {
			frames, err := r.emitAttempt(opID, o)
			if err != nil {
				return nil, err
			}
			out = append(out, frames...)
		}
	}
	for _, opID := range slices.Sorted(maps.Keys(r.searchOps)) {
		if o := r.searchOps[opID]; !o.legs[p.shard].done && r.follows(&o.legs[p.shard].course, lost) {
			frames, err := r.emitLegAttempt(opID, o, p.shard)
			if err != nil {
				return nil, err
			}
			out = append(out, frames...)
		}
	}
	return out, nil
}

// follows aims an operation, or a leg of one, at the member that leads, and
// reports whether that takes a new attempt. One that waits for that member
// already goes on waiting, unless it was sent before lost. One with no attempts
// left ends, so that its caller can begin again.
func (r *Router) follows(c *course, lost cluster.Tick) bool {
	to := r.leaders[c.shard]
	if c.targetIdx == to && c.holdUntil == 0 && r.pending[c.reqID].emittedAt >= lost {
		return false
	}
	delete(r.pending, c.reqID)
	c.targetIdx, c.holdUntil = to, 0
	return true
}
