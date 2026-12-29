package naylamp

import (
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
	"naylamp/engine/raft"
)

// This file moves the point at which the power goes out over the whole write
// path, and requires that every replica still boots. The other durability tests
// ask at one moment, and an order of steps cannot be seen from there.
//
// There are two scenarios. Both cut the power at every write after the arming
// point, and both require that a replica opens again from its own directory.
//
// In lockstep there is one client write on three healthy replicas. It catches
// the order inside Storage.SaveHardState: with f.Sync() after the os.Rename
// that publishes the file, a cut between the two destroys the previous copy and
// leaves nothing that can be read. The TestDropUnsynced and TestQuorumPowerLoss
// tests do not see that.
//
// In the other scenario a replica catches up. The leader committed an entry
// with the acknowledgement of the other follower, and the append that reaches
// the replica that was behind carries the entries and also a commit that covers
// them, so Raft.ready puts the hard state and the entries in one Ready.
// processReady makes the entries durable before the hard state that commits
// them. In the other order, a cut leaves a commit past the end of the log, and
// Raft.Restore refuses the replica with "restored commit exceeds restored log".
// Lockstep does not reach this case, because there the append of an entry
// carries the commit of the one before it.
//
// A group of one node is its own majority and is in the same case on every
// write. It also takes office in one call, with a new term and the first entry of
// that term, and the term has to be on the disk before the entry: Raft.Restore
// refuses a log that is ahead of the hard state with "restored log term exceeds
// hard state term". TestPowerCutSweep_AGroupOfOneStillBoots cuts its power at
// every sync.
//
// The mutations are edits of production code, so they are not in the
// tree. gate/order-guard-test.sh applies them with an overlay and checks
// that these tests turn red.
//
// The sweep of three replicas checks that each one comes back, and not that its
// data does. That is what TestDropUnsynced and TestQuorumPowerLoss check.

// powerCutSweepSeed is fixed. What is worth sweeping is where the power goes
// out, and that is the loop; a seed loop would repeat the same interleaving.
const powerCutSweepSeed = 1

// TestPowerCutSweep_EveryReplicaStillBoots runs both scenarios.
func TestPowerCutSweep_EveryReplicaStillBoots(t *testing.T) {
	t.Run("lockstep", func(t *testing.T) { sweepPowerCut(t, lockstepScenario) })
	t.Run("catching-up", func(t *testing.T) { sweepPowerCut(t, catchUpScenario) })
}

// scenario drives a cluster, and calls arm where the writes to sweep begin. It
// runs once to count those writes, with an arm that notes how many each disk has
// had so far, and then once for each position, with an arm that cuts the power
// there.
type scenario func(t *testing.T, c *powerLossCluster, lead cluster.NodeID, arm func())

// sweepPowerCut moves the cut over every write the scenario issues after the
// arming point, and requires every replica to boot at each position. The
// positions count from the arming point, because ArmCrashAfter counts writes
// from the moment it is armed. With positions taken from a whole run, most of
// them would be past the end and would cut nothing.
func sweepPowerCut(t *testing.T, run scenario) {
	t.Helper()
	writes := countWritesAfterArming(t, run)
	if writes < 2 {
		t.Fatalf("the scenario issued %d writes after the arming point, too few to sweep a cut point through", writes)
	}

	armed, tookBytes := 0, 0
	for k := 1; k <= writes; k++ {
		fired, removed, refused, who, err := runPowerCutAt(t, run, k)
		if fired > 0 {
			armed++
		}
		if removed > 0 {
			tookBytes++
		}
		if refused {
			// Stop at the first replica that does not come back. One is enough,
			// and the message is then the same on every run. It says how many
			// positions passed before.
			t.Fatalf("cut point %d of %d: replica %d did not come back from a power cut: %v (positions that passed before it: %d, bytes this cut removed: %d)",
				k, writes, who, err, k-1, removed)
		}
	}

	// Two checks that the sweep was not empty. The crash has to fire at every
	// position, or some positions were past the end of the armed writes.
	if armed != writes {
		t.Fatalf("the crash fired at only %d of the %d positions swept: the axis does not match the stream it walks", armed, writes)
	}
	// And it has to remove bytes at every position. A policy that cuts at the
	// end of the file fires and takes nothing.
	if tookBytes != writes {
		t.Fatalf("the cut removed bytes at only %d of the %d positions swept: the injector fired without taking anything and the green is empty", tookBytes, writes)
	}
	t.Logf("power cut at each of %d positions after the arming point, all of them fired and all of them removed bytes, and every replica booted every time", writes)
}

// countWritesAfterArming measures the axis: how many writes the busiest replica
// issues from the arming point to the end of the scenario.
func countWritesAfterArming(t *testing.T, run scenario) int {
	t.Helper()
	c := newPowerLossCluster(t, powerCutSweepSeed, func(d *faultio.Disk) faultio.Opener { return d.Opener() })
	lead := driveUntilLeader(t, c.nodes, c.ids, 300)

	at := map[cluster.NodeID]int{}
	run(t, c, lead, func() {
		for _, id := range c.ids {
			at[id] = c.disks[id].Writes()
		}
	})

	most := 0
	for _, id := range c.ids {
		if n := c.disks[id].Writes() - at[id]; n > most {
			most = n
		}
	}
	for _, id := range c.ids {
		if n, ok := c.nodes[id]; ok {
			if err := n.Close(); err != nil {
				t.Fatalf("close %d after the counting pass: %v", id, err)
			}
		}
	}
	return most
}

// runPowerCutAt drives one scenario with the power armed to go out at the k-th
// write after the arming point, then reopens every replica. It reports how many
// disks the crash fired on, how many bytes it removed, and the first replica
// that did not come back.
func runPowerCutAt(t *testing.T, run scenario, k int) (fired int, removed int64, refused bool, who cluster.NodeID, err error) {
	t.Helper()
	c := newPowerLossCluster(t, powerCutSweepSeed, func(d *faultio.Disk) faultio.Opener { return d.Opener() })
	lead := driveUntilLeader(t, c.nodes, c.ids, 300)

	run(t, c, lead, func() {
		for _, id := range c.ids {
			if aerr := c.disks[id].ArmCrashAfter(k, faultio.LoseAllUnsynced()); aerr != nil {
				t.Fatalf("cut point %d: arm %d: %v", k, id, aerr)
			}
		}
	})

	for _, id := range c.ids {
		if c.disks[id].Crashed() {
			fired++
		}
	}
	removed = c.cutPowerToAll(t)

	back, failed := c.reboot(t, powerCutSweepSeed)
	for _, id := range c.ids {
		if ferr, bad := failed[id]; bad {
			return fired, removed, true, id, ferr
		}
	}
	for _, n := range back {
		if cerr := n.Close(); cerr != nil {
			t.Fatalf("cut point %d: close a rebooted replica: %v", k, cerr)
		}
	}
	return fired, removed, false, 0, nil
}

// lockstepScenario arms and then drives one client write through a healthy
// group. An Upsert that fails is not asserted on: the power went out inside it,
// which is the point. What is asserted is what the machines hold afterwards.
func lockstepScenario(t *testing.T, c *powerLossCluster, lead cluster.NodeID, arm func()) {
	t.Helper()
	arm()
	if _, out, uerr := c.nodes[lead].Upsert(77, []float32{0, 1, 0}); uerr == nil {
		pumpDying(c.nodes, out, 4000)
	}
}

// catchUpScenario leaves one replica behind, then arms and heals. The writes
// commit on the other two, which are a majority of three, so the leader's
// commit index runs ahead of the isolated replica's log. Healing sends that
// replica a batch of entries together with a commit that already covers them,
// which is the case the order inside processReady is for.
func catchUpScenario(t *testing.T, c *powerLossCluster, lead cluster.NodeID, arm func()) {
	t.Helper()

	behind := cluster.None
	for _, id := range c.ids {
		if id != lead {
			behind = id
			break
		}
	}
	if behind == cluster.None {
		t.Fatal("no follower to leave behind")
	}

	// The group minus the replica being starved. Frames addressed to it are
	// dropped because it is not in the map, which is how this harness models a
	// partition.
	rest := map[cluster.NodeID]*Node{}
	restIDs := make([]cluster.NodeID, 0, len(c.ids)-1)
	for _, id := range c.ids {
		if id == behind {
			continue
		}
		rest[id] = c.nodes[id]
		restIDs = append(restIDs, id)
	}

	for i := range 3 {
		_, out, uerr := c.nodes[lead].Upsert(uint64(100+i), []float32{float32(i), 1, 0})
		if uerr != nil {
			t.Fatalf("upsert %d on the leader while %d is starved: %v", i, behind, uerr)
		}
		pump(t, rest, out, 4000)
		driveUntilConverged(t, rest, restIDs, 300)
	}

	// The starved replica must really be behind, or the healing carries nothing
	// and the sweep would walk an empty stream.
	if c.nodes[behind].LastIndex() >= c.nodes[lead].LastIndex() {
		t.Fatalf("replica %d is not behind: its log ends at %d and the leader's at %d",
			behind, c.nodes[behind].LastIndex(), c.nodes[lead].LastIndex())
	}

	arm()

	// Heal. The catch-up append is what carries entries and a commit that
	// covers them into the same Ready on the replica that was left behind.
	for range 300 {
		pumpDying(c.nodes, tickAllDying(c.nodes, c.ids), 4000)
		if c.disks[behind].Crashed() {
			break
		}
	}
}

// tickAllDying ticks whatever is still alive and collects what it produced. It
// is the counterpart of pumpDying for the tick side: a node whose machine is
// gone stops answering instead of failing the test.
func tickAllDying(nodes map[cluster.NodeID]*Node, ids []cluster.NodeID) [][]byte {
	var msgs [][]byte
	for _, id := range ids {
		n, ok := nodes[id]
		if !ok {
			continue
		}
		out, err := n.Tick()
		if err != nil {
			continue
		}
		msgs = append(msgs, out...)
	}
	return msgs
}

// TestPowerCutSweep_AGroupOfOneStillBoots cuts the power of a group of one node at
// each of its syncs, before the sync does anything, from its first start on. It
// has to open again every time, with the writes that it acknowledged.
func TestPowerCutSweep_AGroupOfOneStillBoots(t *testing.T) {
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}}}
	for syncs, alive := 0, false; !alive; syncs++ {
		dir := t.TempDir()
		disk := faultio.NewDisk()
		disk.LoseNames()
		left, acked := syncs, uint64(0)
		killed := func() bool { left--; return left < 0 }
		n, err := OpenNode(dir, 1, cfg, 3, testRNG(1), NodeOptions{Opener: faultio.KilledAtSync(disk.Opener(), killed)})
		for i := 0; err == nil && n.Role() != raft.RoleLeader; i++ {
			if i == 100 {
				t.Fatalf("%d syncs: it does not take office", syncs)
			}
			_, err = n.Tick()
		}
		for id := uint64(1); err == nil && id <= 3; id++ {
			// It returns once the write is committed and applied.
			if _, _, err = n.Upsert(id, vecFor(id)); err == nil {
				acked = id
			}
		}
		alive = err == nil

		if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
			t.Fatalf("%d syncs: crash: %v", syncs, err)
		}
		n, err = OpenNode(dir, 1, cfg, 3, testRNG(1), NodeOptions{})
		if err != nil {
			t.Fatalf("%d syncs: it does not open after the cut: %v", syncs, err)
		}
		for id := uint64(1); id <= acked; id++ {
			if _, err := n.store.Get(id); err != nil {
				t.Fatalf("%d syncs: write %d was acknowledged: %v", syncs, id, err)
			}
		}
		_ = n.Close()
	}
}
