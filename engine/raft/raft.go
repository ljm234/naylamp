// Package raft implements the Raft consensus core as a deterministic state
// machine: time enters through Tick, messages through Step, and everything a
// node must act on leaves through a Ready bundle. It owns leader election, log
// replication, snapshot transfer and the four safety properties, with no
// goroutines, wall clock or global randomness of its own.
package raft

import (
	"errors"
	"fmt"
	"math/rand/v2"
	"slices"

	"naylamp/engine/cluster"
)

// Role is the consensus role of a node.
type Role uint8

// The roles a node moves between: every node starts a follower, a follower
// whose election timer fires becomes a candidate, and a candidate that wins a
// majority becomes the leader for its term.
const (
	RoleFollower Role = iota
	RoleCandidate
	RoleLeader
)

// String makes test failures readable.
func (r Role) String() string {
	switch r {
	case RoleFollower:
		return "follower"
	case RoleCandidate:
		return "candidate"
	case RoleLeader:
		return "leader"
	}
	return "unknown"
}

// Lost says why a node that led does not lead any more.
type Lost int

// The reasons: a majority did not answer it, clients hear a peer and not it, or
// another node is at a higher term. The first one is for a node that leads, or
// that has not led.
const (
	LostNothing Lost = iota
	LostQuorum
	LostClient
	LostTerm
)

// String is the word for it in the log of a node.
func (l Lost) String() string {
	switch l {
	case LostNothing:
		return "nothing"
	case LostQuorum:
		return "quorum"
	case LostClient:
		return "client"
	case LostTerm:
		return "term"
	}
	return "unknown"
}

// Options are the timing knobs of the core, measured in logical ticks so the
// simulation owns time completely. The election timeout is randomized per
// reset in [ElectionTicks, 2*ElectionTicks), the paper's mechanism for
// breaking split votes.
type Options struct {
	ElectionTicks  int
	HeartbeatTicks int
	// CheckQuorum makes a leader step down once a majority has been silent for
	// two election timeouts in a row, so an isolated leader releases the term
	// instead of holding it mute forever. Its zero value is off.
	CheckQuorum bool
	// ServiceHealth makes a leader step down when a peer reports having reached a
	// client this window while the leader itself reached none, sustained for the
	// hysteresis window count: the case where a leader still holds quorum with its
	// peers but has gone mute toward clients, which CheckQuorum cannot see. Its
	// zero value is off: no bit is stamped, no set is kept, and no leader ever
	// steps down for it. It is only sound paired with the client router's timeout
	// rotation, which is what stops a redirect hint from bouncing a stuck client
	// straight back to the mute leader; enabling the signal without that rotation
	// lets the recovery deadlock, so the two are one feature and must be turned on
	// together. It also stamps a flag bit that a build which does not know it
	// rejects, so enabling it across a fleet of mixed builds is unsupported (see
	// flagReached).
	ServiceHealth bool
	// ServiceHealthWindows overrides the ServiceHealth hysteresis window count for
	// tuning under simulation; its zero value falls back to the default.
	ServiceHealthWindows int
}

// DefaultOptions keeps heartbeats well below the election timeout. CheckQuorum
// is off here, as in the zero value of Options, so a runtime that wants a leader
// to step down without a majority has to say so.
func DefaultOptions() Options { return Options{ElectionTicks: 10, HeartbeatTicks: 2} }

// defaultCheckQuorumWindows is how many consecutive missed windows a leader
// tolerates before stepping down. Two windows of hysteresis absorb a single
// transient stall (a latency spike that starves one window of acks), which a
// one-window check would misread as a lost quorum, while still catching a
// genuine isolation within a bounded number of windows.
const defaultCheckQuorumWindows = 2

// defaultServiceHealthWindows is how many consecutive windows a leader must see
// a peer reaching a client while it reaches none before it steps down. Two
// windows of hysteresis absorb the healthy first-contact case, a client's first
// request landing on a follower that frames a redirect (turning its bit on) one
// window before the leader has served that client, which a one-window check
// would misread as the leader having gone mute.
const defaultServiceHealthWindows = 2

// snapChunkSize bounds one snapshot chunk on the wire, well below the
// envelope payload cap so framing overhead never pushes a chunk over it.
const snapChunkSize = 64 << 10

// Ready bundles everything the runtime must act on after one call into the
// core, in the order it must act: First, when present, is a hard state to save
// before anything else; Entries are the log records not yet durable and must be
// persisted next; Snapshot, when present, is a fully received image that must be
// saved durably after them; then a dirty HardState; only then may Msgs be handed
// to the transport, and Committed applied to the state machine. A vote or an ack
// that leaves the node before its state is durable is how a crashed node votes
// twice. Entries and Snapshot are each handed exactly once, but for an entry that
// a snapshot asks to write again; see handleSnap. ReadStates are reads whose
// leadership round completed; each is servable once applied reaches its index.
//
// A node can end between any two of these steps, and what is on the disk then has
// to be a state that it can start from. A commit index goes after the entries
// that it covers. A term goes before its entries: a log that is ahead of the hard
// state is refused, because it can also mean that a vote was lost. First is there
// when one call brings a new term and entries or a snapshot. It has that term,
// and the commit index that was saved before.
type Ready struct {
	First      *HardState
	Msgs       []Message
	Entries    []Entry
	Snapshot   *Snapshot
	Committed  []Entry
	ReadStates []ReadState
	HardState  HardState
	Dirty      bool
}

// ErrNotLeader rejects proposals on non-leaders; the caller redirects.
var ErrNotLeader = errors.New("raft: not the leader")

// ErrNotReady rejects a linearizable read on a leader that has not yet
// committed an entry of its own term; the caller retries shortly.
var ErrNotReady = errors.New("raft: leader has no commit in its term yet")

// ReadState is one confirmed linearizable read: a majority answered a
// message sent after the read was registered, so no newer leadership can
// have committed writes this node has not seen up to Index. The caller
// serves the read from its state machine once applied reaches Index.
type ReadState struct {
	Ctx   uint64
	Index uint64
}

// pendingRead is a read whose leadership round has no majority yet.
type pendingRead struct {
	ctx, index uint64
}

// Raft is the pure consensus core: a deterministic state machine with no
// goroutines, no timers, no wall clock and no global randomness. Time enters
// only through Tick, the network only through Step, and everything the node
// must do leaves through Ready. That purity is what lets the DST harness run
// a whole cluster in one goroutine under a single seed.
type Raft struct {
	id   cluster.NodeID
	cfg  cluster.Config
	opts Options
	rng  *rand.Rand

	role   Role
	lost   Lost
	hs     HardState
	log    *Log
	leader cluster.NodeID

	// applied trails hs.Commit; the gap is what Ready.Committed drains.
	applied uint64

	// stableTo is the highest log index already handed out (or restored) as
	// durable. Ready.Entries covers everything above it.
	stableTo uint64

	// restoredTo is the highest log index that came from the disk when this
	// replica was opened, and the bound of PersistedEntries. stableTo would not
	// do: takeUnstable advances it when the entries are handed out to be
	// persisted, and not when storage confirms them. LastIndex() would not
	// either, because it covers everything appended since the open. restoredTo
	// is set once, in Restore, so what it bounds is always on the disk.
	restoredTo uint64

	// snap is the latest snapshot this node holds, kept so a leader can
	// serve followers whose needed entries were compacted away.
	snap *Snapshot

	// inSnap assembles an incoming snapshot chunk by chunk; the buffered
	// length is the expected offset, so resync is just stating it.
	inSnap *Snapshot

	// pendingSnap is a fully received snapshot awaiting its one-time
	// delivery through Ready.
	pendingSnap *Snapshot

	electionElapsed   int
	heartbeatElapsed  int
	randomizedTimeout int

	// CheckQuorum state, all leader-only. recentActive is the set of peers that
	// answered within the current window (the leader is always implicitly
	// active); checkElapsed counts ticks toward the next evaluation; and
	// failedWindows counts consecutive missed windows toward the hysteresis
	// threshold checkQuorumWindows. All are seeded in becomeLeader and cleared
	// in becomeFollower, so none survives a leadership change.
	recentActive       map[cluster.NodeID]bool
	checkElapsed       int
	failedWindows      int
	checkQuorumWindows int

	// ServiceHealth state. clientReached is this node's own bit: it framed an
	// answer to a client within the current window, set through NoteClientReached
	// and window-cleared like recentActive. A follower stamps it on its outbound
	// MsgAppResp; the leader reads its own copy locally. reachedClient is the
	// leader-only set of peers whose MsgAppResp carried that bit this window, the
	// structural parallel to recentActive. reachElapsed counts ticks toward the
	// next window evaluation and reachFailedWindows counts consecutive windows the
	// cede condition held, toward the hysteresis threshold serviceHealthWindows.
	// All are reset in becomeLeader and becomeFollower, so none survives a role
	// change, and all stay nil or zero while the option is off.
	reachedClient        map[cluster.NodeID]bool
	clientReached        bool
	reachElapsed         int
	reachFailedWindows   int
	serviceHealthWindows int

	votes map[cluster.NodeID]bool
	// prevotes counts would-grants of the pending pre-vote round; nil when
	// no round is pending.
	prevotes map[cluster.NodeID]bool
	// noopIndex is the index of the no-op this leader appended on taking
	// office; reads are refused until it commits.
	noopIndex uint64
	// readSeq numbers the reads. pendingReads holds the ones that await a
	// majority, in order, and readStates the confirmed ones not yet handed out.
	readSeq      uint64
	pendingReads []pendingRead
	readStates   []ReadState
	// followers is what this leader keeps about each of the others. It is nil in
	// any other role.
	followers map[cluster.NodeID]*progress

	// dirty says that hs is not the one that was handed out to be saved, which is
	// saved. rewrite is an entry to write again; see handleSnap.
	dirty   bool
	saved   HardState
	rewrite []Entry

	// rejected counts the inbound messages Step refused before looking at what
	// they carried: misrouted, self-addressed, or sent by an id the config does
	// not list.
	rejected uint64
}

// New builds a follower at term 0. The rng is mandatory: the core owns no
// randomness source, so a run depends only on its seed.
func New(id cluster.NodeID, cfg cluster.Config, rng *rand.Rand, opts Options) (*Raft, error) {
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	if !cfg.Contains(id) {
		return nil, fmt.Errorf("raft: node %d is not in the cluster config", id)
	}
	if rng == nil {
		return nil, errors.New("raft: nil rng")
	}
	if opts.ElectionTicks <= 0 || opts.HeartbeatTicks <= 0 {
		return nil, errors.New("raft: timing options must be positive")
	}
	if opts.HeartbeatTicks >= opts.ElectionTicks {
		return nil, errors.New("raft: heartbeat interval must be below the election timeout")
	}
	if opts.CheckQuorum && opts.HeartbeatTicks*2 > opts.ElectionTicks {
		return nil, errors.New("raft: CheckQuorum needs at least two heartbeat intervals per election timeout")
	}
	r := &Raft{id: id, cfg: cfg, opts: opts, rng: rng, log: NewLog(),
		checkQuorumWindows: defaultCheckQuorumWindows, serviceHealthWindows: defaultServiceHealthWindows}
	if opts.ServiceHealthWindows > 0 {
		r.serviceHealthWindows = opts.ServiceHealthWindows
	}
	r.becomeFollower(0, cluster.None)
	return r, nil
}

// Restore seeds a fresh core with the state a node's storage recovered: the
// persisted hard state, the durable snapshot when one exists, and the
// surviving log entries, contiguous from the position right after the
// snapshot (or from index 1 without one). Restored entries and snapshot are
// already durable, so they are never handed out again; the committed prefix
// beyond the snapshot is deliberately not marked applied, so the first Ready
// replays it through the normal Committed path. The snapshot itself is the
// applied image and the runtime rebuilds from it directly, so applied starts
// at its index, and the effective commit can never sit below it: a snapshot
// is committed state by construction. Restore is only valid on a core that
// has processed nothing.
func (r *Raft) Restore(hs HardState, snap *Snapshot, entries []Entry) error {
	if r.hs.Term != 0 || r.hs.Vote != cluster.None || r.log.LastIndex() != 0 || r.applied != 0 {
		return errors.New("raft: restore on a core that already has state")
	}
	base := uint64(0)
	if snap != nil {
		if snap.Index == 0 {
			return errors.New("raft: restored snapshot at index zero")
		}
		r.log.ResetToSnapshot(snap.Index, snap.Term)
		r.snap = snap
		r.applied = snap.Index
		base = snap.Index
	}
	for i, e := range entries {
		if e.Index != base+uint64(i)+1 {
			return fmt.Errorf("raft: restored entries have a gap at position %d", i)
		}
	}
	if len(entries) > 0 {
		if err := r.log.Append(entries...); err != nil {
			return fmt.Errorf("raft: restore append: %w", err)
		}
	}
	if r.log.LastTerm() > hs.Term {
		return errors.New("raft: restored log term exceeds hard state term")
	}
	if hs.Commit > r.log.LastIndex() {
		return errors.New("raft: restored commit exceeds restored log")
	}
	r.hs, r.saved = hs, hs
	if snap != nil && r.hs.Commit < snap.Index {
		r.hs.Commit = snap.Index
		r.dirty = true // persist the corrected floor on the next flush
	}
	r.stableTo = r.log.LastIndex()
	r.restoredTo = r.log.LastIndex()
	return nil
}

// Compact folds the applied prefix through index into the given snapshot
// image and keeps the bytes so this node, as a leader, can bring far-behind
// followers up by installation. Only committed history may ever be
// compacted, and the position must exist in the log with that exact term.
func (r *Raft) Compact(index, term uint64, data []byte) error {
	if index > r.hs.Commit {
		return fmt.Errorf("raft: compact to %d beyond commit %d", index, r.hs.Commit)
	}
	if err := r.log.CompactTo(index, term); err != nil {
		return err
	}
	r.snap = &Snapshot{Index: index, Term: term, Data: data}
	return nil
}

// ID returns this node's id.
func (r *Raft) ID() cluster.NodeID { return r.id }

// Role returns the current consensus role.
func (r *Raft) Role() Role { return r.role }

// Lost returns why this node lost the lead the last time that it had it.
func (r *Raft) Lost() Lost { return r.lost }

// Term returns the current term.
func (r *Raft) Term() uint64 { return r.hs.Term }

// Leader returns the node this one believes leads the current term, or None.
func (r *Raft) Leader() cluster.NodeID { return r.leader }

// LastIndex exposes the log tail for tests and the harness oracle.
func (r *Raft) LastIndex() uint64 { return r.log.LastIndex() }

// RejectedMessages counts what Step turned away at the door. A refusal produces
// an empty Ready, which is also what an ordinary message produces, so the
// counter is the only thing that tells the two apart.
func (r *Raft) RejectedMessages() uint64 { return r.rejected }

// CommittedEntries returns a copy of the committed log entries this node still
// holds, those at or below the commit index and above the compaction base, in
// index order. It is read-only and for audits: it never proposes, applies or
// emits a message, and it is on no consensus or client path. The slice is a
// fresh copy, so a caller cannot reach the array of the log. Entries already
// folded into a snapshot are below the base and are not returned; an audit that
// needs the whole committed history runs with compaction off.
func (r *Raft) CommittedEntries() []Entry {
	all := r.log.Slice(1)
	n := 0
	for n < len(all) && all[n].Index <= r.hs.Commit {
		n++
	}
	return all[:n]
}

// PersistedEntries returns the entries this replica restored from disk, in
// order, without the cut at the commit index that CommittedEntries
// applies. An entry can be durable here while this replica does not know
// yet that it is committed: the leader raises its commit index after a
// quorum has acknowledged, and a follower learns it from a later message.
// An audit that asked only about committed entries would report a lost
// write where nothing was lost.
//
// It is bounded by restoredTo, so it never returns anything appended since the
// open. What was folded into a snapshot is below the compaction base and no
// longer in the log, so an audit that needs the whole record runs with
// compaction off, as engine/cmd/naylampd/verifylog.go does.
//
// It is read-only: it copies out of the log and changes nothing.
func (r *Raft) PersistedEntries() []Entry {
	all := r.log.Slice(1)
	n := 0
	for n < len(all) && all[n].Index <= r.restoredTo {
		n++
	}
	return all[:n]
}

// Tick advances logical time by one unit. Followers and candidates count
// toward an election timeout; leaders count toward the heartbeat cadence, on
// which a message that got no answer is sent again.
func (r *Raft) Tick() Ready {
	var msgs []Message
	if r.role == RoleLeader {
		if r.opts.CheckQuorum {
			r.checkElapsed++
			if r.checkElapsed >= r.opts.ElectionTicks {
				r.checkElapsed = 0
				// Evaluate the window before sweeping it: reading then clearing
				// keeps the first tick of the next window from seeing an empty
				// set and misreading a healthy leader as quorumless.
				active := r.quorumActive()
				r.sweepActive()
				if active {
					r.failedWindows = 0
				} else {
					r.failedWindows++
					if r.failedWindows >= r.checkQuorumWindows {
						// A majority has gone silent for checkQuorumWindows
						// windows straight: step down at the same term with no
						// known leader, and emit nothing this tick so no late
						// heartbeat re-pins a follower's lease and blocks the
						// election that must now happen.
						r.stepDown(LostQuorum)
						return r.ready(nil)
					}
				}
			}
		}
		if r.opts.ServiceHealth {
			r.reachElapsed++
			if r.reachElapsed >= r.opts.ElectionTicks {
				r.reachElapsed = 0
				// Evaluate before sweeping, the same order CheckQuorum uses above:
				// a peer reached a client this window and this leader reached none.
				ceding := len(r.reachedClient) > 0 && !r.clientReached
				r.sweepReached()
				if ceding {
					r.reachFailedWindows++
					if r.reachFailedWindows >= r.serviceHealthWindows {
						// The leader has been mute toward clients while a peer served
						// them for serviceHealthWindows straight: step down at the
						// same term with no known leader and emit nothing, byte for
						// byte the CheckQuorum branch above, so a late heartbeat does
						// not re-pin a follower's lease and block the election that
						// must now happen.
						r.stepDown(LostClient)
						return r.ready(nil)
					}
				} else {
					r.reachFailedWindows = 0
				}
			}
		}
		for _, p := range r.followers {
			if p.awaited {
				p.waited++
			}
		}
		r.heartbeatElapsed++
		if r.heartbeatElapsed >= r.opts.HeartbeatTicks {
			r.heartbeatElapsed = 0
			msgs = r.heartbeats()
		}
	} else {
		if r.opts.ServiceHealth {
			r.reachElapsed++
			if r.reachElapsed >= r.opts.ElectionTicks {
				r.reachElapsed = 0
				// A non-leader keeps only its own bit, window-cleared so it never
				// stamps a stale reach onto a later MsgAppResp.
				r.clientReached = false
			}
		}
		r.electionElapsed++
		if r.electionElapsed >= r.randomizedTimeout {
			msgs = r.preCampaign()
		}
	}
	return r.ready(msgs)
}

// quorumActive reports whether a majority, the leader included, has answered
// within the current CheckQuorum window. The leader always counts itself, the
// same self-inclusion maybeCommit uses when it seeds the match set with its own
// last index; comparing only peers against Quorum would demand every follower
// be live and defeat the point of a majority.
func (r *Raft) quorumActive() bool {
	active := 1
	for _, peer := range r.cfg.Peers(r.id) {
		if r.recentActive[peer] {
			active++
		}
	}
	return active >= r.cfg.Quorum()
}

// markActive records that a peer answered this leader at the current term. The
// response handlers call it on every answer, granted or not: the answer itself
// proves the peer still reaches this leadership, exactly the reasoning
// confirmRead already applies to a read round. It is a no-op off the leader or
// when CheckQuorum is disabled, where recentActive is nil.
func (r *Raft) markActive(from cluster.NodeID) {
	if r.recentActive != nil {
		r.recentActive[from] = true
	}
}

// sweepActive clears the activity set so each window measures only
// itself: an answer three windows ago must not keep in office a
// leader that is isolated now.
func (r *Raft) sweepActive() {
	r.recentActive = make(map[cluster.NodeID]bool, len(r.cfg.Nodes)-1)
}

// NoteClientReached records that this node framed an answer to a client within
// the current window. A follower stamps the resulting bit on its next MsgAppResp
// so a leader learns the peer is reaching clients; the leader reads its own copy
// locally when it evaluates whether to cede. It is a no-op while the
// service-health option is off, so the runtime may call it on every client
// answer without a branch of its own.
func (r *Raft) NoteClientReached() {
	if r.opts.ServiceHealth {
		r.clientReached = true
	}
}

// markReached folds a peer's reached bit into the leader's window set, the
// structural parallel to markActive. It is a no-op off the leader or while the
// option is off, where reachedClient is nil.
func (r *Raft) markReached(from cluster.NodeID) {
	if r.reachedClient != nil {
		r.reachedClient[from] = true
	}
}

// sweepReached clears the leader's reach set and its own bit at a
// window boundary, the parallel to sweepActive, so each window measures
// only itself: a peer that reached a client three windows ago must not
// make the leader cede now.
func (r *Raft) sweepReached() {
	r.reachedClient = make(map[cluster.NodeID]bool, len(r.cfg.Nodes)-1)
	r.clientReached = false
}

// Propose appends data to the leader's log and starts replicating it,
// returning the assigned index. Followers reject; the layer above redirects.
func (r *Raft) Propose(data []byte) (uint64, Ready, error) {
	if r.role != RoleLeader {
		return 0, r.ready(nil), ErrNotLeader
	}
	idx := r.log.LastIndex() + 1
	if err := r.log.Append(Entry{Index: idx, Term: r.hs.Term, Data: data}); err != nil {
		return 0, r.ready(nil), err
	}
	r.maybeCommit() // a single-node majority commits on the spot
	return idx, r.ready(r.replicateAll()), nil
}

// Step processes one inbound message. Term handling comes first and is
// uniform, exactly as the paper specifies: a higher term always converts the
// receiver to follower before the message is considered; a lower term is
// answered (so a stale leader or candidate learns and steps down) or, for
// stale responses, dropped.
func (r *Raft) Step(m Message) Ready {
	// Three reasons to refuse a message, and none is about its content. It is
	// addressed to another node. It says it comes from this one, which the
	// protocol never does, since every broadcast walks cfg.Peers. Or its sender
	// is not in the configuration.
	//
	// The last check is here and not at the edge because this is where the
	// configuration is, and because client traffic comes from an id that is not
	// a member. Only consensus traffic has to come from a peer.
	//
	// Host.deliver covers the other half: it checks that a sender is who it
	// says it is. A stranger that uses its own name passes that, and the
	// routing client, which belongs to no group, holds a certificate of the
	// cluster. The read round and both votes are counted with a map keyed by
	// m.From, so without this check a stranger would be counted. Without the
	// one in Host.deliver, a real member could use the name of another.
	if m.To != r.id || m.From == r.id || !r.cfg.Contains(m.From) {
		r.rejected++
		return r.ready(nil)
	}

	// Pre-vote traffic is handled before the uniform term rules on purpose:
	// a MsgPreVote carries a prospective term that must never bump the
	// receiver, and a MsgPreVoteResp either echoes that prospective term or
	// carries a real one, which its handler inspects itself.
	switch m.Kind {
	case MsgPreVote:
		return r.ready([]Message{r.handlePreVote(m)})
	case MsgPreVoteResp:
		return r.ready(r.handlePreVoteResp(m))
	}

	var msgs []Message
	switch {
	case m.Term > r.hs.Term:
		lead := cluster.None
		if m.Kind == MsgApp || m.Kind == MsgSnap {
			lead = m.From
		}
		r.becomeFollower(m.Term, lead)
	case m.Term < r.hs.Term:
		switch m.Kind {
		case MsgVote:
			msgs = append(msgs, Message{Kind: MsgVoteResp, From: r.id, To: m.From, Term: r.hs.Term})
		case MsgApp:
			msgs = append(msgs, Message{Kind: MsgAppResp, From: r.id, To: m.From, Term: r.hs.Term, LastIndex: r.log.LastIndex()})
		case MsgSnap:
			msgs = append(msgs, Message{Kind: MsgSnapResp, From: r.id, To: m.From, Term: r.hs.Term, LogIndex: m.LogIndex})
		}
		return r.ready(msgs)
	}

	switch m.Kind {
	case MsgVote:
		msgs = append(msgs, r.handleVote(m))
	case MsgVoteResp:
		msgs = append(msgs, r.handleVoteResp(m)...)
	case MsgApp:
		msgs = append(msgs, r.handleApp(m))
	case MsgAppResp:
		msgs = append(msgs, r.handleAppResp(m)...)
	case MsgSnap:
		msgs = append(msgs, r.handleSnap(m))
	case MsgSnapResp:
		msgs = append(msgs, r.handleSnapResp(m)...)
	}
	return r.ready(msgs)
}

// becomeFollower converts the node. The vote clears only when the term
// advances: within one term a node never forgets who it voted for, that is
// the one-vote-per-term rule. Outbound transfer state belongs to leadership
// and is dropped with it.
func (r *Raft) becomeFollower(term uint64, leader cluster.NodeID) {
	if r.role == RoleLeader {
		r.lost = LostTerm // stepDown is for the other two reasons
	}
	if term > r.hs.Term {
		r.hs.Term = term
		r.hs.Vote = cluster.None
		r.dirty = true
	}
	r.role = RoleFollower
	r.leader = leader
	r.votes = nil
	r.prevotes = nil
	r.pendingReads = nil
	r.followers = nil
	r.recentActive = nil
	r.checkElapsed = 0
	r.failedWindows = 0
	r.reachedClient = nil
	r.clientReached = false
	r.reachElapsed = 0
	r.reachFailedWindows = 0
	r.resetElectionTimer()
}

// stepDown ends the leadership of this node at its own term, and it knows of no
// other leader.
func (r *Raft) stepDown(why Lost) {
	r.becomeFollower(r.hs.Term, cluster.None)
	r.lost = why
}

// preCampaign runs the pre-vote round: before incrementing its term, a node
// asks whether a majority would grant it a vote for the next one. Nothing
// durable changes during the round, so an isolated replica whose timer
// fires forever cannot inflate terms and force a re-election when it
// rejoins. Only a majority of would-grants starts the real campaign.
func (r *Raft) preCampaign() []Message {
	r.resetElectionTimer()
	r.prevotes = map[cluster.NodeID]bool{r.id: true}
	if len(r.prevotes) >= r.cfg.Quorum() {
		r.prevotes = nil
		return r.campaign() // single-node cluster: nothing to ask
	}
	msgs := make([]Message, 0, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		msgs = append(msgs, Message{
			Kind: MsgPreVote, From: r.id, To: peer, Term: r.hs.Term + 1,
			LogIndex: r.log.LastIndex(), LogTerm: r.log.LastTerm(),
		})
	}
	return msgs
}

// handlePreVote answers whether this node would vote for the prospective
// term, changing no state at all. It refuses while it believes in a fresh
// leader, one heard from within a full election timeout, or while it is the
// leader itself: pre-vote exists to protect a healthy leader from a
// disruptive rejoiner, and log completeness alone cannot tell those apart.
// The one-vote-per-term rule does not apply, since nothing is granted yet,
// only predicted.
func (r *Raft) handlePreVote(m Message) Message {
	leaderFresh := r.role == RoleLeader ||
		(r.leader != cluster.None && r.electionElapsed < r.opts.ElectionTicks && r.prevotes == nil)
	grant := !leaderFresh &&
		m.Term > r.hs.Term &&
		r.log.IsUpToDate(m.LogIndex, m.LogTerm)
	resp := Message{Kind: MsgPreVoteResp, From: r.id, To: m.From, Granted: grant}
	if grant {
		resp.Term = m.Term // echo the prospective term the grant is for
	} else {
		resp.Term = r.hs.Term // a stale pre-candidate learns the real term
	}
	return resp
}

// handlePreVoteResp counts would-grants for the pending round and starts
// the real campaign on a majority. A rejection carrying a term above ours
// converts to follower at it: a real term exists this node has not seen.
func (r *Raft) handlePreVoteResp(m Message) []Message {
	if !m.Granted {
		if m.Term > r.hs.Term {
			r.becomeFollower(m.Term, cluster.None)
		}
		return nil
	}
	if r.prevotes == nil || m.Term != r.hs.Term+1 || r.role == RoleLeader {
		return nil // stale response from an abandoned or finished round
	}
	r.prevotes[m.From] = true
	if len(r.prevotes) >= r.cfg.Quorum() {
		r.prevotes = nil
		return r.campaign()
	}
	return nil
}

// campaign starts (or restarts, on a split vote) an election.
func (r *Raft) campaign() []Message {
	r.role = RoleCandidate
	r.leader = cluster.None
	r.hs.Term++
	r.hs.Vote = r.id
	r.dirty = true
	r.votes = map[cluster.NodeID]bool{r.id: true}
	r.resetElectionTimer()
	if len(r.votes) >= r.cfg.Quorum() {
		return r.becomeLeader() // single-node cluster: elected on the spot
	}
	msgs := make([]Message, 0, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		msgs = append(msgs, Message{
			Kind: MsgVote, From: r.id, To: peer, Term: r.hs.Term,
			LogIndex: r.log.LastIndex(), LogTerm: r.log.LastTerm(),
		})
	}
	return msgs
}

// becomeLeader takes office and appends a no-op entry of the new term. The
// commit rule 5.4.2 only counts majorities of the leader's own term, so
// without this entry anything left over from previous terms would stay
// uncommitted until the first client proposal; the no-op commits it now.
func (r *Raft) becomeLeader() []Message {
	r.role = RoleLeader
	r.lost = LostNothing
	r.leader = r.id
	r.heartbeatElapsed = 0
	r.prevotes = nil
	// CheckQuorum starts a fresh window seeded from the majority that just
	// elected this leader: those peers answered a heartbeat's-breadth ago, so
	// the first window can never demote a leader whose real heartbeat round has
	// not yet come back. The counters restart with the new term.
	r.checkElapsed = 0
	r.failedWindows = 0
	r.recentActive = nil
	if r.opts.CheckQuorum {
		r.recentActive = make(map[cluster.NodeID]bool, len(r.cfg.Nodes)-1)
		for voter := range r.votes {
			if voter != r.id {
				r.recentActive[voter] = true
			}
		}
	}
	r.reachElapsed = 0
	r.reachFailedWindows = 0
	r.reachedClient = nil
	r.clientReached = false
	if r.opts.ServiceHealth {
		// A fresh leader starts with an empty reach set. Unlike CheckQuorum there is
		// nothing to seed: even if a peer's bit lands during the first window and the
		// cede condition holds, the hysteresis means one window only raises the
		// counter and never steps the leader down, so the healthy first-contact case
		// is carried by serviceHealthWindows rather than by a seed.
		r.reachedClient = make(map[cluster.NodeID]bool, len(r.cfg.Nodes)-1)
	}
	r.followers = make(map[cluster.NodeID]*progress, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		r.followers[peer] = r.newProgress(r.log.LastIndex() + 1)
	}
	noop := Entry{Index: r.log.LastIndex() + 1, Term: r.hs.Term}
	if err := r.log.Append(noop); err != nil {
		// Appending a fresh entry at the tail cannot fail; treat it as the
		// programming error it would be.
		panic(err)
	}
	r.noopIndex = noop.Index
	r.pendingReads = nil
	r.maybeCommit()
	return r.replicateAll()
}

// resetElectionTimer draws a fresh randomized timeout. Randomizing per reset
// is what breaks repeated split votes (5.2).
func (r *Raft) resetElectionTimer() {
	r.electionElapsed = 0
	r.randomizedTimeout = r.opts.ElectionTicks + r.rng.IntN(r.opts.ElectionTicks)
}

// handleVote applies the voting rules: one vote per term, and only for a
// candidate whose log is at least as up to date as ours (5.4.1). Granting
// resets the election timer; a mere request does not.
func (r *Raft) handleVote(m Message) Message {
	grant := (r.hs.Vote == cluster.None || r.hs.Vote == m.From) &&
		r.log.IsUpToDate(m.LogIndex, m.LogTerm)
	if grant {
		if r.hs.Vote == cluster.None {
			r.hs.Vote = m.From
			r.dirty = true
		}
		r.resetElectionTimer()
	}
	return Message{Kind: MsgVoteResp, From: r.id, To: m.From, Term: r.hs.Term, Granted: grant}
}

// handleVoteResp counts grants for the current candidacy.
func (r *Raft) handleVoteResp(m Message) []Message {
	if r.role != RoleCandidate || !m.Granted {
		return nil
	}
	r.votes[m.From] = true
	if len(r.votes) >= r.cfg.Quorum() {
		return r.becomeLeader()
	}
	return nil
}

// handleApp is the follower side of AppendEntries at the current term:
// recognize the leader, delegate matching and conflict resolution to the
// log, and advance the commit index capped at the last position this batch
// actually confirmed (a longer stale tail must not ride along).
func (r *Raft) handleApp(m Message) Message {
	r.recognizeLeader(m.From)
	// reached carries this node's own window bit back to the leader on the same
	// MsgAppResp, granted or not; it stays false unless the option is enabled.
	reached := r.opts.ServiceHealth && r.clientReached
	lastNew := m.LogIndex + uint64(len(m.Entries))
	first := r.log.firstNew(m.Entries)
	if _, ok := r.log.TryAppend(m.LogIndex, m.LogTerm, m.Entries); !ok {
		return Message{Kind: MsgAppResp, From: r.id, To: m.From, Term: r.hs.Term, LogIndex: m.LogIndex, LastIndex: r.log.LastIndex(), ReadCtx: m.ReadCtx, Reached: reached}
	}
	if first != 0 && first <= r.stableTo {
		// The batch replaced entries that storage already has, so they are
		// handed out again from the first that changed. The entries that this
		// node had, which a leader sends again when an answer is late, are not:
		// they are on the disk.
		r.stableTo = first - 1
	}
	// A batch can end before the commit index of this node, so the smaller of
	// the two is compared with it and not the commit index of the leader alone.
	if commit := min(m.Commit, lastNew); commit > r.hs.Commit {
		r.hs.Commit = commit
		r.dirty = true
	}
	return Message{Kind: MsgAppResp, From: r.id, To: m.From, Term: r.hs.Term, Granted: true, LastIndex: lastNew, ReadCtx: m.ReadCtx, Reached: reached}
}

// recognizeLeader is the shared reaction to leader traffic at the current
// term: a candidate learns a leader exists and steps down, a follower notes
// it and resets its election timer. A leader receiving leader traffic at its
// own term would mean two leaders in one term; absent that safety violation
// it cannot happen, and the harness invariant checker is the alarm if it
// ever does.
func (r *Raft) recognizeLeader(from cluster.NodeID) {
	switch r.role {
	case RoleCandidate:
		r.becomeFollower(r.hs.Term, from)
	case RoleFollower:
		r.leader = from
		r.prevotes = nil
		r.resetElectionTimer()
	}
}

// handleSnap is the follower side of chunked snapshot installation. The
// buffered length is the expected offset: a chunk landing exactly there is
// appended and acknowledged, anything else is answered with the expected
// offset so the sender resyncs, which covers loss, duplication and
// reordering on an at-most-once transport. The final chunk installs: the log
// resets per section 7, applied and commit move to the position of the
// snapshot, because the image is the applied state, and the image is handed to
// the runtime exactly once through Ready for durable saving before any message
// leaves.
//
// A node that has committed up to the snapshot or beyond has nothing to gain
// from it, and would go back to an older state if it installed it. Such a
// snapshot is late. The answer is the one a batch would get, up to the commit
// index, which every later leader has too, and it ends the transfer.
//
// The commit index does not follow the leader's past the snapshot here. The
// log keeps what it had after that position, and those entries can come from
// an older leader. Only an append says whether they agree.
func (r *Raft) handleSnap(m Message) Message {
	r.recognizeLeader(m.From)
	if r.inSnap != nil && r.inSnap.Index <= r.hs.Commit {
		r.inSnap = nil
	}
	if m.LogIndex <= r.hs.Commit {
		return Message{Kind: MsgAppResp, From: r.id, To: m.From, Term: r.hs.Term, Granted: true, LastIndex: r.hs.Commit}
	}
	resp := Message{Kind: MsgSnapResp, From: r.id, To: m.From, Term: r.hs.Term, LogIndex: m.LogIndex}
	if r.inSnap == nil || r.inSnap.Index != m.LogIndex || r.inSnap.Term != m.LogTerm {
		r.inSnap = &Snapshot{Index: m.LogIndex, Term: m.LogTerm}
	}
	expected := uint64(len(r.inSnap.Data))
	if m.Offset != expected {
		resp.Offset = expected
		return resp
	}
	r.inSnap.Data = append(r.inSnap.Data, m.Chunk...)
	resp.Granted = true
	resp.Offset = uint64(len(r.inSnap.Data))
	if !m.Done {
		return resp
	}

	snap := r.inSnap
	r.inSnap = nil
	// When the entry at this position is of another term, the log drops it and all
	// that follows, and the one on the disk has to do the same, or the next start
	// would read those entries after the snapshot. Written again, the entry takes
	// the place of what the disk has from its index on, and the snapshot covers it.
	if old, ok := r.log.Entry(snap.Index); ok && old.Term != snap.Term && old.Index < r.log.LastIndex() {
		r.rewrite = []Entry{old}
	}
	r.log.ResetToSnapshot(snap.Index, snap.Term)
	r.snap = snap
	r.applied = snap.Index
	r.hs.Commit = snap.Index
	r.dirty = true
	r.stableTo = min(max(r.stableTo, snap.Index), r.log.LastIndex())
	r.pendingSnap = snap
	return resp
}

// handleSnapResp takes a follower's transfer forward. A chunk that was accepted
// moves the offset on, and one that was refused moves it to where the follower
// says it is. An answer that names the chunk already on its way, or one before
// it that was accepted, is late or repeated and starts nothing: otherwise each
// copy of an answer would start another chain of chunks. An answer that covers
// the whole image ends the transfer, counts the position of the snapshot as
// replicated and goes back to entries.
func (r *Raft) handleSnapResp(m Message) []Message {
	if r.role != RoleLeader {
		return nil
	}
	r.markActive(m.From)
	p := r.followers[m.From]
	if !p.snapshot || m.LogIndex != r.snap.Index {
		return nil // for a transfer that ended, or for an older snapshot
	}
	if m.Granted && m.Offset >= uint64(len(r.snap.Data)) {
		r.answered(p)
		p.snapshot, p.offset, p.probing = false, 0, false
		if r.snap.Index > p.match {
			p.match = r.snap.Index
			r.maybeCommit()
		}
		p.next = max(p.next, r.snap.Index+1)
		return r.replicate(m.From)
	}
	if m.Offset == p.offset || (m.Granted && m.Offset < p.offset) {
		return nil
	}
	r.answered(p)
	p.offset = m.Offset
	return []Message{r.sendNext(m.From)}
}

// handleAppResp takes the replication to one follower forward, or repairs it.
// An answer that accepts moves the match on and runs the commit rule, and the
// next batch leaves once the one on its way was answered. A refusal moves next
// back, to the end of the follower's log when it is shorter, and a probe
// leaves at once without waiting for a heartbeat.
func (r *Raft) handleAppResp(m Message) []Message {
	if r.role != RoleLeader {
		return nil
	}
	r.markActive(m.From)
	if m.Reached {
		r.markReached(m.From)
	}
	p := r.followers[m.From]
	if m.ReadCtx > p.readAck {
		// Any answer at this term counts toward the read round, granted or
		// not: a log mismatch is repair business, while the answer itself
		// proves the sender still recognizes this leadership.
		p.readAck = m.ReadCtx
		r.confirmReads()
	}
	if m.Granted {
		if m.LastIndex > p.match {
			p.match = m.LastIndex
			r.maybeCommit()
		}
		// next follows the answer even when match, which only rises, does not
		// move: a follower that lost entries it had confirmed is sent them
		// again from where it is.
		p.next = max(p.next, m.LastIndex+1)
		if m.LastIndex == p.next-1 {
			p.probing = false // it has everything before next
		}
		switch {
		case p.snapshot && p.next > r.log.baseIndex:
			// A late answer shows that it has what the snapshot would bring.
			r.answered(p)
			p.snapshot, p.offset = false, 0
		case !p.snapshot && m.LastIndex >= p.last:
			r.answered(p)
		}
		return r.replicate(m.From)
	}
	// A refusal that names another position answers an older message, and what
	// it asked for was done already.
	if p.snapshot || m.LogIndex != p.next-1 {
		return nil
	}
	p.next = max(min(p.next-1, m.LastIndex+1), 1)
	r.answered(p)
	p.probing = true
	return []Message{r.sendNext(m.From)}
}

// RequestRead registers a linearizable read. It captures the commit index as
// the read's index and asks every follower to confirm the leadership. Only
// answers to messages sent after this registration count, and a majority of
// them proves no newer leader can have committed writes this node has not
// seen. The read arrives through Ready.ReadStates; the caller serves it once
// applied reaches the delivered index. A single node cluster is its own
// majority and confirms on the spot.
func (r *Raft) RequestRead() (uint64, Ready, error) {
	if r.role != RoleLeader {
		return 0, r.ready(nil), ErrNotLeader
	}
	if r.hs.Commit < r.noopIndex {
		return 0, r.ready(nil), ErrNotReady
	}
	r.readSeq++
	r.pendingReads = append(r.pendingReads, pendingRead{ctx: r.readSeq, index: r.hs.Commit})
	r.confirmReads()
	msgs := make([]Message, 0, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		msgs = append(msgs, r.heartbeat(peer))
	}
	return r.readSeq, r.ready(msgs), nil
}

// newestRead returns the context that every MsgApp of a leader carries: that of
// the newest read that awaits its majority, or zero when none does. An answer to
// it also counts for the reads before, which were registered earlier. A round
// whose messages are lost is offered again with the next heartbeat.
func (r *Raft) newestRead() uint64 {
	if len(r.pendingReads) == 0 {
		return 0
	}
	return r.pendingReads[len(r.pendingReads)-1].ctx
}

// confirmReads delivers the pending reads up to the highest context that a
// majority has answered, the leader included.
func (r *Raft) confirmReads() {
	acks := make([]uint64, 0, len(r.cfg.Nodes))
	acks = append(acks, r.readSeq)
	for _, peer := range r.cfg.Peers(r.id) {
		acks = append(acks, r.followers[peer].readAck)
	}
	confirmed := majority(acks, r.cfg.Quorum())
	n := 0
	for n < len(r.pendingReads) && r.pendingReads[n].ctx <= confirmed {
		r.readStates = append(r.readStates, ReadState{Ctx: r.pendingReads[n].ctx, Index: r.pendingReads[n].index})
		n++
	}
	r.pendingReads = r.pendingReads[n:]
}

// majority returns the highest value that at least quorum of the given ones
// reach. It sorts them in place.
func majority(values []uint64, quorum int) uint64 {
	slices.Sort(values)
	return values[len(values)-quorum]
}

// maybeCommit advances the commit index to the highest position replicated
// on a majority, restricted to entries of the current term (5.4.2): counting
// an old-term majority is the paper's figure 8 data-loss scenario. A
// position at the compaction base is exempt from the term restriction only
// in the sense that it is already committed by construction, so the check
// below can never move commit backwards through it.
func (r *Raft) maybeCommit() {
	matches := make([]uint64, 0, len(r.cfg.Nodes))
	matches = append(matches, r.log.LastIndex())
	for _, peer := range r.cfg.Peers(r.id) {
		matches = append(matches, r.followers[peer].match)
	}
	n := majority(matches, r.cfg.Quorum())
	if n <= r.hs.Commit {
		return
	}
	if term, ok := r.log.Term(n); !ok || term != r.hs.Term {
		return
	}
	r.hs.Commit = n
	r.dirty = true
}

// takeCommitted drains the entries between applied and the commit index.
func (r *Raft) takeCommitted() []Entry {
	if r.applied >= r.hs.Commit {
		return nil
	}
	out := make([]Entry, 0, r.hs.Commit-r.applied)
	for i := r.applied + 1; i <= r.hs.Commit; i++ {
		e, ok := r.log.Entry(i)
		if !ok {
			break
		}
		out = append(out, e)
	}
	r.applied = r.hs.Commit
	return out
}

// takeUnstable hands out the log suffix not yet durable, exactly once.
func (r *Raft) takeUnstable() []Entry {
	if r.log.LastIndex() <= r.stableTo {
		return nil
	}
	out := r.log.Slice(r.stableTo + 1)
	r.stableTo = r.log.LastIndex()
	return out
}

// takeSnapshot hands out a fully received snapshot, exactly once.
func (r *Raft) takeSnapshot() *Snapshot {
	s := r.pendingSnap
	r.pendingSnap = nil
	return s
}

// ready packages one call's outcome. Order matters and mirrors the runtime
// contract: a new term first, then unstable entries, then the received snapshot,
// then hard state, then messages.
func (r *Raft) ready(msgs []Message) Ready {
	rd := Ready{
		Msgs:       msgs,
		Entries:    r.takeUnstable(),
		Snapshot:   r.takeSnapshot(),
		Committed:  r.takeCommitted(),
		ReadStates: r.readStates,
		HardState:  r.hs,
		Dirty:      r.dirty,
	}
	if r.rewrite != nil {
		rd.Entries = append(r.rewrite, rd.Entries...)
	}
	if r.hs.Term != r.saved.Term && (len(rd.Entries) > 0 || rd.Snapshot != nil) {
		rd.First = &HardState{Term: r.hs.Term, Vote: r.hs.Vote, Commit: r.saved.Commit}
		rd.Dirty = r.hs != *rd.First
	}
	r.dirty, r.saved, r.rewrite = false, r.hs, nil
	r.readStates = nil
	return rd
}
