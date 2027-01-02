package naylamp

import (
	"fmt"
	"path/filepath"
	"testing"

	"naylamp/engine/faultio/drive"
)

// TestDrive_EveryAcknowledgedWriteIsOnAMajority runs the group of
// power_dst_test.go with the folder of each node in a real file system, on a
// drive that loses its cache with the power. The processes are killed at random
// moments, and no machine loses its power. That comes afterwards: the three
// lose it at once, at many moments of that run. Each time the three nodes have
// to start from what is left, and two of them have to hold each write that was
// acknowledged by then. gate/p2.sh does the same on real machines, whose disks
// keep their cache when the power of the machine is cut.
//
// Without its syncs the same group has to lose some, or not to start.
func TestDrive_EveryAcknowledgedWriteIsOnAMajority(t *testing.T) {
	// Six seeds have every kind of group: with and without snapshots, and with log
	// files of each size.
	drive.Each(t, 6, func(t *testing.T, kind string, seeds uint64) {
		moments, cached, acked := 0, 0, 0
		for seed := range seeds {
			m, c, a, wrong := cutDrives(t, kind, seed, false)
			moments, cached, acked = moments+m, cached+c, acked+a
			for _, what := range wrong {
				t.Errorf("seed %d, %s", seed, what)
			}
		}
		t.Logf("drive: %s, seeds=%d acked=%d moments=%d cached=%d", kind, seeds, acked, moments, cached)
		if cached < moments/4 {
			t.Errorf("a cache had something at %d of %d moments, want a quarter of them", cached, moments)
		}
		if _, _, _, wrong := cutDrives(t, kind, 0, true); len(wrong) == 0 {
			t.Error("without its syncs the group lost nothing, so this test would not see it")
		}
	})
}

// cutDrives runs a seed over three new drives, and starts what is left after
// their power goes, at some forty moments. deaf leaves the syncs out. It
// returns how many moments they were, at how many of them some cache had
// something, how many writes the group acknowledged, and what was wrong.
func cutDrives(t *testing.T, kind string, seed uint64, deaf bool) (moments, cached, acked int, wrong []string) {
	t.Helper()
	log := &drive.Log{}
	drives, dirs := make([]*drive.Drive, 3), make([]string, 3)
	for i := range drives {
		drives[i] = drive.New(t, log, kind)
		dirs[i] = filepath.Join(drives[i].Dir(), "node")
	}
	g := newCutGroup(t, seed, dirs...)
	g.real, g.deaf = true, deaf
	at := map[uint64]int{} // the moment when each write was acknowledged
	g.said = func(id uint64) {
		if _, before := at[id]; !before {
			at[id] = log.Now()
		}
	}
	begin := log.Now()
	g.rounds()
	end := log.Now()
	for i, m := range g.machines {
		// It closes every file, and takes nothing from them.
		if err := m.disk.Crash(func(_ string, _, size int64) int64 { return size }); err != nil {
			t.Fatal(err)
		}
		drives[i].Close()
	}

	for moment := begin; moment <= end; moment += 1 + g.rng.IntN(max(1, (end-begin)/20)) {
		moments++
		held, some := map[uint64]int{}, false // on how many nodes each write is
		for i, d := range drives {
			some = d.Left(moment, g.rng, func(dir string) {
				ids, err := g.idsOn(g.machines[i], filepath.Join(dir, "node"))
				if err != nil {
					wrong = append(wrong, fmt.Sprintf("moment %d: node %d does not start: %v", moment, i+1, err))
				}
				for id := range ids {
					held[id]++
				}
			}) || some
		}
		if some {
			cached++
		}
		for id, when := range at {
			if when <= moment && held[id] < 2 {
				wrong = append(wrong, fmt.Sprintf("moment %d: write %d was acknowledged, and %d of the three have it", moment, id, held[id]))
			}
		}
	}
	return moments, cached, len(at), wrong
}

// idsOn starts a node over a folder, and returns the writes that are there,
// those that it does not know to be committed too.
func (g *cutGroup) idsOn(m *cutMachine, dir string) (map[uint64]bool, error) {
	n, err := OpenNode(dir, m.id, g.cfg, 3, testRNG(1), NodeOptions{})
	if err != nil {
		return nil, err
	}
	defer func() { _ = n.Close() }()
	ids := map[uint64]bool{}
	for _, id := range n.store.IDs() {
		ids[id] = true
	}
	commands, err := n.PersistedCommands()
	for _, c := range commands {
		ids[c.ID] = true
	}
	return ids, err
}
