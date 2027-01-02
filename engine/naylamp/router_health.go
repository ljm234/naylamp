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
// the client's own link that is down. When somebody answers again, the link
// works, and the other connections can take longer. TCP sends again what was
// lost after a wait that doubles each time, so one that has not worked for some
// time can take that long again. So from then on a member that owes an answer
// can miss as many more rounds as fit in the time for which it has owed it. It
// is the same with the first answer after the client had nothing to ask for a
// while, because it does not know whether its link worked then.
//
// A member that the client never heard, or not for half a minute, has no
// connection with it any more (see cluster.TCPTransport), and the first packet
// of a new one is sent again only after a second. So it has at least that time,
// from when it began to owe an answer. That is enough when it is less than a
// tenth of a second away, there and back.
//
// A node takes what it gets in order, so a question also waits behind what
// others have sent to it. So each member can also miss the rounds that fit in
// twice the time that its last answer took, or the last operation that the
// group served when that took longer. What is older than a minute does not
// count. A leader with more work than it can do would lose its place otherwise,
// and so would the next one, which gets the same work and has not answered yet.
//
// The time to come back begins anew after each silence. With a link that fails
// now and then, a leader that is mute would always get more of it. So a member
// that answers nothing can miss no more than longestReturn more in all, which
// is about as long as the transport keeps a connection on which nothing
// arrives.
//
// A client does not see that its link was down when that took less than two
// rounds. If the connection with the leader tried again just then, it can take
// longer than this, and the leader can lose its place with nothing wrong in it.
const (
	missedRounds  = 3
	longestReturn = 50
	openRounds    = 10
	idleRounds    = 300
)

// doublings is how many times the wait of an attempt doubles at most.
const doublings = 4

// health is what a client knows of the groups, one watch for each shard, and
// where each node is in them.
type health struct {
	groups []watch
	places map[cluster.NodeID]place
}

type place struct{ shard, member int }

// watch is what is known of one group, whose members are in the order of the
// group. While asking is set, and an operation waits or one has just been
// dropped, they are asked who leads, in rounds, until one of them says that it
// does.
type watch struct {
	members []member
	asking  bool
	asked   cluster.Tick // when the last round went out, or zero
	began   cluster.Tick // when the first one did, since somebody waits, or zero
	heard   cluster.Tick // when the last answer of any of them came, or zero
	until   cluster.Tick // they are asked until then though no operation waits
	served  wait         // how long the last operation that one of them served took
}

// member is what is known of one node.
type member struct {
	heard    cluster.Tick   // when its last answer came, or zero
	took     wait           // how long the last one took of which that is known
	closed   bool           // whether its connection can have been closed since then
	names    cluster.NodeID // the leader that its last answer named, or zero
	asked    cluster.Tick   // when the last question that it answered went out, or zero
	sent     cluster.Tick   // when the last thing went out to it, or zero
	owes     cluster.Tick   // since when something that went out to it may not have got there, or zero
	answered bool           // whether it has answered since the last round
	missed   int            // the rounds that another one answered since it last did, or since the link is back
	more     int            // how many more it can miss then, as its time to come back
	late     int            // and how many more, because its answers take long
	all      int            // the rounds that another one answered since it last did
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

// begin starts the rounds of questions. Who answers the next one is not known,
// and what each member has missed stays: an operation can end long before a
// member has missed so much that it is given up, and the next one goes on.
func (w *watch) begin() {
	w.asking, w.began = true, 0
	for i := range w.members {
		w.members[i].answered = false
	}
}

// count ends a round that somebody answered, of the ones that go out every so
// many ticks, and takes note of who did not. At the first one that a member
// misses, it is worked out how many it can miss.
func (w *watch) count(every cluster.Tick) {
	if !slices.ContainsFunc(w.members, func(m member) bool { return m.answered }) {
		return
	}
	for i := range w.members {
		m := &w.members[i]
		if !m.answered {
			if m.missed == 0 {
				m.more, m.late = w.time(m, every)
			}
			m.missed++
			m.all++
		}
		m.answered = false
	}
}

// time is how many rounds more a member can miss, from the last one on. more is
// its time to come back: that round, and the ones that fit in the time for
// which it had owed an answer then. When its connection has to be opened first,
// they are at least the ones until openRounds after it began to owe. late is
// the ones that fit in twice the time that its last answer took, or the last
// operation that one of them served, without what is old.
func (w *watch) time(m *member, every cluster.Tick) (more, late int) {
	owed := int((w.asked - m.owes) / every) //nolint:gosec // rounds
	if m.heard == 0 || m.closed || w.asked-m.heard > idleRounds*every {
		owed = max(owed, openRounds-owed)
	}
	for _, last := range []wait{m.took, w.served} {
		if w.asked <= last.until+forgetTicks { // it can have come since that round
			late = max(late, int(2*last.long/every)) //nolint:gosec // rounds
		}
	}
	return 1 + owed, late
}

// back is for the first answer in some time. The link works, and it is not
// known whether it did before, so what each member has missed says nothing, and
// it has its time anew. One that the client does not hear had it already.
func (w *watch) back() {
	for i := range w.members {
		if m := &w.members[i]; !m.lost() {
			m.missed = 0
		}
	}
}

// lost reports whether a member has missed so many of the rounds of questions
// that the client says that it does not hear it.
func (m *member) lost() bool {
	late := missedRounds + m.late
	return m.missed >= late+m.more || m.all >= late+longestReturn
}

// goes takes note that something goes out to a member, which has to answer it.
// When nothing had for longestReturn rounds, what the member missed then is old
// news. If it owed an answer, its connection can have been closed since.
func (m *member) goes(now, every cluster.Tick) {
	if now-m.sent > longestReturn*every {
		m.closed = m.owes != 0
		m.missed, m.all, m.owes = 0, 0, 0
	}
	m.sent = now
	if m.owes == 0 {
		m.owes = now
	}
}

// hears takes note of an answer that came from a node, whatever it is to.
func (r *Router) hears(from cluster.NodeID, resp ClientResponse) {
	if r.health == nil {
		return
	}
	w, m := r.health.of(from)
	if m == nil {
		return
	}
	sent := r.sent.when(resp.ReqID) // when what it answers went out, or zero
	if resp.Status == StatusLeader {
		if sent = cluster.Tick(resp.ReqID); sent > r.now {
			sent = 0 // it answers a client that had this id before
		}
	}
	quiet := r.now - w.heard // for how long nobody was heard
	w.heard = r.now
	m.heard, m.names, m.answered = r.now, resp.Leader, true
	m.missed, m.all, m.closed = 0, 0, false
	if sent != 0 {
		m.took = wait{long: r.now - sent, until: r.now}
		if resp.Status == StatusOK {
			w.served = m.took
		}
	}
	switch {
	case sent >= m.sent:
		m.owes = 0
	case m.owes != 0:
		// The answer came over one of the two connections. What went out after the
		// request that it answers can still wait in the other one.
		m.owes = max(m.owes, sent)
	}
	if quiet >= 2*r.probeTicks { // nobody answered a round, or there was none
		w.back()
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

// patience is for how long an attempt waits at least before it is sent again.
// That is RetransmitTicks, and twice as long for each attempt before it, in a
// row, that nobody answered. A client that has just begun does not know how
// long its target takes, and each attempt is one more that a busy one has to
// get through. When something has come from the target since the attempt went
// out, it is there and takes long, so that is twice as long again. Without the
// signal it is always RetransmitTicks, because nothing but the end of its
// attempts tells a caller to look for another node.
//
// When an attempt has waited for half of RetransmitTicks and there was no
// question in that time, the members of the group are asked who leads, whatever
// else has come from the target. A leader that takes long hears that way that
// this client hears it (see NoteHeard of raft.Raft).
func (r *Router) patience(ref pendingRef) cluster.Tick {
	if r.health == nil {
		return r.retransmitTicks
	}
	w, m := r.health.of(ref.target)
	if 2*(r.now-ref.emittedAt) >= r.retransmitTicks {
		r.ask(w)
	}
	times := ref.silent
	if m.heard > ref.emittedAt {
		times++
	}
	return r.retransmitTicks << min(times, doublings)
}

// ask begins the rounds of questions of a group, unless they go on already or
// the last one went out less than half of RetransmitTicks ago. From many
// callers that stop waiting one after the other, a busy group would get one in
// every tick otherwise.
func (r *Router) ask(w *watch) {
	if !w.asking && (w.asked == 0 || 2*(r.now-w.asked) >= r.retransmitTicks) {
		w.begin()
	}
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
		if !r.waiting(shard) && r.now >= w.until {
			w.begin()
			continue
		}
		if w.began == 0 {
			w.began = r.now
		} else {
			w.count(r.probeTicks)
		}
		for i, node := range r.shards.Groups[shard].Nodes {
			m := &w.members[i]
			req := ClientRequest{Op: ReqLeader, ReqID: uint64(r.now), Heard: r.saysHeard(node.ID)}
			// What it named before somebody waited is old news. One that named itself
			// since then is asked no more.
			if _, led := r.health.of(m.names); led != nil && m.asked >= w.began && led.lost() {
				req.ID = uint64(m.names)
			}
			frame, err := EncodeClientRequest(r.id, node.ID, req)
			if err != nil {
				return nil, err
			}
			out = append(out, frame)
			m.goes(r.now, r.probeTicks)
		}
		w.asked = r.now
	}
	return out, nil
}

// askOn has the members of a group asked who leads for longestReturn rounds,
// when nobody waits any more for an operation that none of them has answered.
// Its caller can rest now, and a leader that is mute would keep its place if
// each operation ended before the client can say that it does not hear it.
func (r *Router) askOn(shard int) {
	if r.health == nil {
		return
	}
	w := &r.health.groups[shard]
	w.until = r.now + longestReturn*r.probeTicks
	r.ask(w)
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
	w.asking = false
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
// already goes on waiting, unless it was sent before lost. Then it was the link
// that took it, and not a busy node, and its waits begin anew. One with no
// attempts left ends, so that its caller can begin again.
func (r *Router) follows(c *course, lost cluster.Tick) bool {
	to := r.leaders[c.shard]
	if c.targetIdx == to && c.holdUntil == 0 {
		if r.pending[c.reqID].emittedAt >= lost {
			return false
		}
		c.silent = 0
	}
	delete(r.pending, c.reqID)
	c.targetIdx, c.holdUntil = to, 0
	return true
}
