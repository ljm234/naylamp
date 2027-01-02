package naylamp

import (
	"math/rand/v2"
	"os"
	"strconv"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
	"naylamp/engine/raft"
)

// This file runs a group of three nodes on machines that lose what was not
// synced, and ends the nodes at random moments of their writes. A process is
// killed when it asks for a sync, before the sync does anything, and what it had
// written stays in the memory of its machine for the next one. Or its machine
// loses the power there, and that memory with it. Or the three machines lose
// theirs at once. A process can end in these ways while it starts, too.
//
// The other sweeps stop a node in order, with everything synced, so they cannot
// see a step of a write that is missing or out of place. Here no node may refuse
// to start, no term may have two leaders, and at the end the three have every
// write that the group acknowledged, and every one that any of them had applied.
//
// Some mistakes need a chain of ends that seldom comes up here, like a compaction
// that deletes a segment too early. Those have tests of their own in engine/raft.

// cutMachine is one of the three machines, with the process that runs on it.
type cutMachine struct {
	id     cluster.NodeID
	dir    string
	disk   *faultio.Disk
	node   *Node // nil when no process runs
	starts uint64
	took   int // the snapshots of a leader that this process took, as last counted

	left  int  // the syncs that the process has before its end, or 0 when none is planned
	power bool // the machine loses its power then, and not only the process
	ended bool // that moment came, and nobody has taken the process away yet
}

// atSync is asked at every sync of the process, and says whether it is over.
func (m *cutMachine) atSync() bool {
	if m.left > 0 {
		m.left--
		m.ended = m.left == 0
	}
	return m.ended
}

// plan says that the process ends at one of its next syncs.
func (g *cutGroup) plan(m *cutMachine) {
	m.left, m.power = 1+g.rng.IntN(6), g.rng.IntN(2) == 0 && !g.real
}

// cutCounts is what happened in one seed, or in all of them.
type cutCounts struct {
	acked, terms, installs                 int
	kills, cuts, blackouts, endedInTheOpen int
	losses                                 int // the times that a machine lost something with its power
	holes                                  int // the ones that left a hole in a file
}

// cutFlight is a frame on its way, and the round when it arrives.
type cutFlight struct {
	at    int
	frame []byte
}

// cutGroup is the simulation of one seed.
type cutGroup struct {
	t        *testing.T
	seed     uint64
	rng      *rand.Rand
	cfg      cluster.Config
	opts     NodeOptions
	machines []*cutMachine
	real     bool            // the folders are on drives, whose power goes when this is over
	deaf     bool            // and nothing is synced there
	said     func(id uint64) // told of every acknowledgement, if it is there

	round int
	wire  []cutFlight
	alone cluster.NodeID // no frame goes between this node and the others before the round until
	until int
	calm  bool // the faults are over, those of the network too

	asked   uint64          // the last write that was sent, whose id is its number
	acked   map[uint64]bool // the ones that a node acknowledged
	applied map[uint64]bool // the ones that were in the store of some node
	leaders map[uint64]cluster.NodeID
	counts  cutCounts
}

func (g *cutGroup) fatalf(format string, args ...any) {
	g.t.Helper()
	g.t.Fatalf("seed %d, round %d: "+format, append([]any{g.seed, g.round}, args...)...)
}

// powerBack gives a machine that has no power a memory with nothing in it. Over
// a drive the memory is the one of the kernel, and a sync is one of its own.
func (g *cutGroup) powerBack(m *cutMachine) {
	m.disk = faultio.NewDisk()
	if !g.real || g.deaf {
		m.disk.SkipRealSync()
	}
	if !g.real {
		m.disk.LoseNames()
		m.disk.LeaveHoles(g.rng)
	}
}

func (g *cutGroup) losePower(m *cutMachine) {
	if err := m.disk.Crash(faultio.LoseSuffixAt(g.rng)); err != nil {
		g.fatalf("cut the power of %d: %v", m.id, err)
	}
	if m.disk.BytesCut() > 0 {
		g.counts.losses++
	}
	if m.disk.Holes() > 0 {
		g.counts.holes++
	}
	m.node, m.left, m.ended = nil, 0, false
	g.powerBack(m)
}

// over takes a process away if it ended in the call that was just made.
func (g *cutGroup) over(m *cutMachine) bool {
	switch {
	case !m.ended:
		return false
	case m.power:
		g.counts.cuts++
		g.losePower(m)
	default:
		g.counts.kills++
		m.node, m.ended = nil, false
	}
	return true
}

func (g *cutGroup) start(m *cutMachine) {
	m.starts++
	opts := g.opts
	opts.Opener = faultio.KilledAtSync(m.disk.Opener(), m.atSync)
	n, err := OpenNode(m.dir, m.id, g.cfg, 3, testRNG(g.seed*0x9E3779B97F4A7C15+uint64(m.id)*0x100000001B3+m.starts), opts)
	if g.over(m) {
		g.counts.endedInTheOpen++
		return
	}
	if err != nil {
		g.fatalf("node %d does not start: %v", m.id, err)
	}
	m.node, m.took = n, 0
}

// after is what follows every call into a node: its frames go out, unless the
// process ended in the call.
func (g *cutGroup) after(m *cutMachine, frames [][]byte, err error) {
	if g.over(m) {
		return
	}
	if err != nil {
		g.fatalf("node %d: %v", m.id, err)
	}
	if c := m.node.Consensus(); c.Role == raft.RoleLeader {
		if was, ok := g.leaders[c.Term]; ok && was != m.id {
			g.fatalf("term %d has two leaders, %d and %d", c.Term, was, m.id)
		}
		g.leaders[c.Term] = m.id
	}
	for _, id := range m.node.store.IDs() {
		g.applied[id] = true
	}
	g.counts.installs += m.node.installs - m.took
	m.took = m.node.installs
	for _, f := range frames {
		g.send(f)
	}
}

// lost says whether a frame is of the node that is alone.
func (g *cutGroup) lost(env cluster.Envelope) bool {
	return g.round < g.until && (env.From == g.alone || env.To == g.alone)
}

// send puts a frame on the network, where it waits for one to four rounds. Some
// are lost, and some arrive twice. The answers to the client arrive at once.
func (g *cutGroup) send(frame []byte) {
	env, err := cluster.DecodeMessage(frame)
	if err != nil {
		g.fatalf("decode a frame: %v", err)
	}
	if env.To == routerID {
		resp, err := DecodeClientResponse(env)
		if err != nil {
			g.fatalf("decode an answer: %v", err)
		}
		if resp.Status == StatusOK {
			if g.acked[resp.ReqID] = true; g.said != nil {
				g.said(resp.ReqID)
			}
		}
		return
	}
	copies := 1
	if p := g.rng.Float64(); g.lost(env) || !g.calm && p < 0.05 {
		copies = 0
	} else if !g.calm && p < 0.08 {
		copies = 2
	}
	for range copies {
		g.wire = append(g.wire, cutFlight{g.round + 1 + g.rng.IntN(4), frame})
	}
}

// write sends one more write to a node that leads, if there is one. There can be
// two, when one is alone and has not noticed yet.
func (g *cutGroup) write() bool {
	var lead []*cutMachine
	for _, m := range g.machines {
		if m.node != nil && m.node.Role() == raft.RoleLeader {
			lead = append(lead, m)
		}
	}
	if len(lead) == 0 {
		return false
	}
	m := lead[g.rng.IntN(len(lead))]
	g.asked++
	req, err := EncodeClientRequest(routerID, m.id, ClientRequest{Op: ReqUpsert, ReqID: g.asked, ID: g.asked, Vec: vecFor(g.asked)})
	if err != nil {
		g.fatalf("encode a write: %v", err)
	}
	frames, err := m.node.HandleMessage(req)
	g.after(m, frames, err)
	return true
}

// advance is one round: a tick for each node, the frames that arrive, and some of
// the work that a node leaves for later, or all of it once it is calm.
func (g *cutGroup) advance() {
	g.round++
	for _, m := range g.machines {
		if m.node != nil {
			frames, err := m.node.Tick()
			g.after(m, frames, err)
		}
	}
	var due, later []cutFlight
	for _, f := range g.wire {
		if f.at <= g.round {
			due = append(due, f)
		} else {
			later = append(later, f)
		}
	}
	g.wire = later
	g.rng.Shuffle(len(due), func(i, j int) { due[i], due[j] = due[j], due[i] })
	for _, f := range due {
		env, err := cluster.DecodeMessage(f.frame)
		if err != nil {
			g.fatalf("decode a frame: %v", err)
		}
		if m := g.machines[env.To-1]; m.node != nil && !g.lost(env) {
			frames, err := m.node.HandleMessage(f.frame)
			g.after(m, frames, err)
		}
	}
	for _, m := range g.machines {
		for some := g.rng.IntN(4); m.node != nil && m.node.HasWork() && (g.calm || some > 0); some-- {
			frames, err := m.node.Apply()
			g.after(m, frames, err)
		}
	}
}

// faults plans the end of a node now and then, takes the power of the three at
// once more rarely, leaves one alone for a while, and starts again the ones that
// are down.
func (g *cutGroup) faults() {
	switch p := g.rng.Float64(); {
	case p < 0.06:
		if m := g.machines[g.rng.IntN(len(g.machines))]; m.node != nil && m.left == 0 {
			g.plan(m)
		}
	case p < 0.07 && !g.real:
		g.counts.blackouts++
		for _, m := range g.machines {
			g.losePower(m)
		}
	case p < 0.09 && g.round >= g.until:
		g.alone, g.until = g.machines[g.rng.IntN(len(g.machines))].id, g.round+10+g.rng.IntN(40)
	}
	for _, m := range g.machines {
		if m.node == nil && g.rng.Float64() < 0.1 {
			if g.rng.IntN(4) == 0 {
				g.plan(m)
			}
			g.start(m)
		}
	}
}

// agree reports whether the three nodes have the same log and the same state.
func (g *cutGroup) agree() bool {
	first := g.machines[0].node
	for _, m := range g.machines {
		if m.node.HasWork() || m.node.LastIndex() != first.LastIndex() || m.node.StateHash() != first.StateHash() {
			return false
		}
	}
	return true
}

// newCutGroup makes the simulation of a seed, with the folder of each machine.
func newCutGroup(t *testing.T, seed uint64, dirs ...string) *cutGroup {
	g := &cutGroup{
		t: t, seed: seed, rng: testRNG(seed ^ 0x90E72C0790E72C07),
		cfg:   cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}},
		acked: map[uint64]bool{}, applied: map[uint64]bool{}, leaders: map[uint64]cluster.NodeID{},
	}
	// Without snapshots or with one every few entries, over one file or many, and
	// applying at once or later.
	g.opts = NodeOptions{
		CompactEvery: []uint64{0, 3, 8}[seed%3],
		SegmentBytes: []int64{0, 200, 600}[(seed/3)%3],
		ApplyLater:   (seed/9)%2 == 0,
	}
	for i, n := range g.cfg.Nodes {
		g.machines = append(g.machines, &cutMachine{id: n.ID, dir: dirs[i]})
	}
	return g
}

// rounds runs the group with its faults.
func (g *cutGroup) rounds() {
	for _, m := range g.machines {
		g.powerBack(m)
		g.start(m)
	}
	for range 400 {
		g.advance()
		if g.rng.Float64() < 0.3 {
			g.write()
		}
		g.faults()
	}
}

func runCutSeed(t *testing.T, seed uint64) cutCounts {
	t.Helper()
	g := newCutGroup(t, seed, t.TempDir(), t.TempDir(), t.TempDir())
	defer func() {
		for _, m := range g.machines {
			_ = m.disk.Crash(faultio.LoseAllUnsynced()) // it closes every file
			_ = os.RemoveAll(m.dir)                     // so that many seeds do not fill the disk
		}
	}()
	g.rounds()

	// No more faults. They all start, take one more write, and agree.
	g.calm, g.until = true, 0
	for _, m := range g.machines {
		if m.left = 0; m.node == nil {
			g.start(m)
		}
	}
	last := uint64(0)
	for i := 0; last == 0 || !g.acked[last] || !g.agree(); i++ {
		if i == 3000 {
			g.fatalf("the three do not agree after the faults")
		}
		if i%200 == 0 {
			last = 0 // no leader, or one that is one no more
		}
		if last == 0 && g.write() {
			last = g.asked
		}
		g.advance()
	}
	for _, m := range g.machines {
		for _, of := range []struct {
			what string
			ids  map[uint64]bool
		}{{"acknowledged", g.acked}, {"applied", g.applied}} {
			for id := range of.ids {
				if _, err := m.node.store.Get(id); err != nil {
					g.fatalf("node %d lost write %d, which was %s: %v", m.id, id, of.what, err)
				}
			}
		}
	}
	g.counts.acked, g.counts.terms = len(g.acked), len(g.leaders)
	return g.counts
}

// TestPowerDST_Seeded runs 300 seeds of that, 40 with -short, and as many as
// NAYLAMP_CUT_SEEDS says when it is set, from 10 on. Enough has to happen in them:
// each count has a floor for every ten seeds, at about half of what they give.
func TestPowerDST_Seeded(t *testing.T) {
	seeds := 300
	if testing.Short() {
		seeds = 40
	}
	if env := os.Getenv("NAYLAMP_CUT_SEEDS"); env != "" {
		v, err := strconv.Atoi(env)
		if err != nil || v < 10 {
			t.Fatalf("NAYLAMP_CUT_SEEDS=%q is not a number from 10 on. NAYLAMP_CUT_SEED runs one seed again", env)
		}
		seeds = v
	}
	var sum cutCounts
	for seed := 1; seed <= seeds; seed++ {
		c := runCutSeed(t, uint64(seed))
		sum.acked += c.acked
		sum.terms += c.terms
		sum.installs += c.installs
		sum.kills += c.kills
		sum.cuts += c.cuts
		sum.blackouts += c.blackouts
		sum.endedInTheOpen += c.endedInTheOpen
		sum.losses += c.losses
		sum.holes += c.holes
	}
	t.Logf("power DST: seeds=%d acked=%d terms=%d installs=%d kills=%d cuts=%d blackouts=%d endedInTheOpen=%d losses=%d holes=%d",
		seeds, sum.acked, sum.terms, sum.installs, sum.kills, sum.cuts, sum.blackouts, sum.endedInTheOpen, sum.losses, sum.holes)
	for _, f := range []struct {
		what       string
		got, floor int // in all the seeds, and what every ten of them have to give
	}{
		{"acknowledged writes", sum.acked, 100},
		{"terms with a leader", sum.terms, 27},
		{"snapshots taken from a leader", sum.installs, 7},
		{"processes killed", sum.kills, 40},
		{"machines that lost their power", sum.cuts, 40},
		{"times that the three lost it at once", sum.blackouts, 20},
		{"processes that ended while they started", sum.endedInTheOpen, 17},
		{"times that a machine lost something with it", sum.losses, 28},
		{"times that it left a hole in a file", sum.holes, 4},
	} {
		if floor := seeds / 10 * f.floor; f.got < floor {
			t.Errorf("%s: %d in %d seeds, and the floor is %d", f.what, f.got, seeds, floor)
		}
	}
}

// TestPowerDST_SeededReplay runs again one seed of the sweep, the one that
// NAYLAMP_CUT_SEED names, and skips when the variable is not set.
func TestPowerDST_SeededReplay(t *testing.T) {
	env := os.Getenv("NAYLAMP_CUT_SEED")
	if env == "" {
		t.Skip("set NAYLAMP_CUT_SEED to replay one seed of the power sweep")
	}
	seed, err := strconv.ParseUint(env, 10, 64)
	if err != nil {
		t.Fatalf("NAYLAMP_CUT_SEED=%q invalid", env)
	}
	t.Logf("power DST, seed %d: %+v", seed, runCutSeed(t, seed))
}
