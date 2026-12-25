package raft

import (
	"fmt"

	"naylamp/engine/cluster"
)

// maxBatchBytes bounds the entries of one MsgApp, in encoded bytes. A batch
// always carries one entry, whatever its size.
const maxBatchBytes = 1 << 20

// progress is what a leader keeps about one follower.
//
// At most one message with data, a batch of entries or a chunk of the snapshot,
// is on its way to a follower at any time. What is written while its answer is
// awaited goes together in the next batch. So the messages and the bytes a
// write costs do not grow with how many writes are in flight, nor with how far
// behind a follower is. Heartbeats carry no entries and keep their own rhythm.
type progress struct {
	// next is the index of the next entry to send, and match the highest one
	// the follower is known to have.
	next, match uint64

	// awaited says that a message with data has no answer yet, and last is the
	// highest index that its answer can confirm. waited counts the ticks since
	// it was sent, and patience is how many go by before it is sent again,
	// which repeated records. patience follows how long the answers take.
	awaited  bool
	last     uint64
	waited   int
	patience int
	repeated bool

	// probing is set from the moment the follower refuses an entry's position
	// until it accepts one. The messages in between carry no entries, because
	// the follower would refuse them too.
	probing bool

	// snapshot says that the entries the follower needs were compacted away, so
	// it is being sent the snapshot. offset is where its next chunk begins.
	snapshot bool
	offset   uint64

	// readAck is the newest read context the follower has answered.
	readAck uint64
}

// newProgress is a follower of which nothing is known yet. It is assumed to have
// everything up to next, and its first answer says whether that is so.
func (r *Raft) newProgress(next uint64) *progress {
	return &progress{next: next, patience: r.shortestPatience()}
}

// shortestPatience is two heartbeats, or the election timeout when that is less.
func (r *Raft) shortestPatience() int {
	return min(2*r.opts.HeartbeatTicks, r.opts.ElectionTicks)
}

// answered ends the wait for the message with data that was on its way. The next
// one waits twice what this one took. When the message was sent more than once,
// the answer does not say which copy it is for, so it measures nothing and the
// patience stays as it is.
func (r *Raft) answered(p *progress) {
	if p.awaited && !p.repeated {
		p.patience = min(max(2*p.waited, r.shortestPatience()), r.opts.ElectionTicks)
	}
	p.awaited = false
	p.repeated = false
	p.waited = 0
}

// replicate sends a follower the entries it lacks, unless a message with data is
// already on its way to it.
func (r *Raft) replicate(to cluster.NodeID) []Message {
	p := r.followers[to]
	if p.awaited || (!p.snapshot && p.next > r.log.LastIndex()) {
		return nil
	}
	return []Message{r.sendNext(to)}
}

// replicateAll calls replicate for every follower, in the order of the
// configuration, so that a run depends only on its seed.
func (r *Raft) replicateAll() []Message {
	msgs := make([]Message, 0, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		msgs = append(msgs, r.replicate(peer)...)
	}
	return msgs
}

// heartbeats builds what a leader sends to every follower at each heartbeat
// interval. A message with data that has waited too long for its answer is
// sent again in the place of the heartbeat, and then waits twice as long, up
// to the election timeout. So a follower that is slow, and not gone, does not
// get the same batch over and over.
func (r *Raft) heartbeats() []Message {
	msgs := make([]Message, 0, len(r.cfg.Nodes)-1)
	for _, peer := range r.cfg.Peers(r.id) {
		p := r.followers[peer]
		if p.awaited && p.waited >= p.patience {
			p.patience = min(2*p.patience, r.opts.ElectionTicks)
			p.repeated = true
			msgs = append(msgs, r.sendNext(peer))
			continue
		}
		msgs = append(msgs, r.heartbeat(peer))
	}
	return msgs
}

// heartbeat builds a MsgApp with no entries. It names the entry before the next
// one to send, so its answer says whether the logs agree there, and the
// follower learns the commit index up to it. When that entry is no longer in
// the log it names the start, which every log has.
func (r *Raft) heartbeat(to cluster.NodeID) Message {
	prev := r.followers[to].next - 1
	term, ok := r.log.Term(prev)
	if !ok {
		prev, term = 0, 0
	}
	return Message{
		Kind: MsgApp, From: r.id, To: to, Term: r.hs.Term,
		LogIndex: prev, LogTerm: term, Commit: r.hs.Commit, ReadCtx: r.newestRead(),
	}
}

// sendNext builds the next message with data for a follower and starts the wait
// for its answer: a batch from next on, a probe with no entries while the
// follower refuses the position before them, or a chunk of the snapshot when
// the entries it needs were compacted away.
func (r *Raft) sendNext(to cluster.NodeID) Message {
	p := r.followers[to]
	p.awaited = true
	p.waited = 0
	if p.next <= r.log.baseIndex {
		// The base only advances through Compact, Restore or an installed
		// snapshot, and the three set the image, so its absence here is a
		// programming error.
		if r.snap == nil {
			panic(fmt.Sprintf("raft: follower %d needs compacted history but no snapshot is held", to))
		}
		p.snapshot = true
		return r.snapChunk(to)
	}
	prev := p.next - 1
	term, ok := r.log.Term(prev)
	if !ok {
		panic(fmt.Sprintf("raft: no term for prev index %d", prev))
	}
	var entries []Entry
	if !p.probing {
		entries = r.log.batch(p.next, maxBatchBytes)
	}
	p.last = prev + uint64(len(entries))
	return Message{
		Kind: MsgApp, From: r.id, To: to, Term: r.hs.Term,
		LogIndex: prev, LogTerm: term, Entries: entries, Commit: r.hs.Commit, ReadCtx: r.newestRead(),
	}
}

// snapChunk builds the chunk of the snapshot that begins at the offset of a
// follower. The last one carries the done flag, and an empty image still has
// one, so the follower sees a definite end.
func (r *Raft) snapChunk(to cluster.NodeID) Message {
	p := r.followers[to]
	data := r.snap.Data
	size := uint64(len(data))
	p.offset = min(p.offset, size)
	end := min(p.offset+snapChunkSize, size)
	return Message{
		Kind: MsgSnap, From: r.id, To: to, Term: r.hs.Term,
		LogIndex: r.snap.Index, LogTerm: r.snap.Term,
		Offset: p.offset, Chunk: data[p.offset:end], Done: end == size,
		Commit: r.hs.Commit,
	}
}
