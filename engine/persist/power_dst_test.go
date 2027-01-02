package persist

import (
	"testing"

	"naylamp/engine/faultio"
	"naylamp/engine/vector"
)

// This file is for one database what power_dst_test.go of engine/naylamp is for a
// group. It opens the database, writes and makes checkpoints, and the process ends
// when it asks for a random sync: it is killed, or its machine loses the power.
// Then another one opens what is there, many times over, and it can end while it
// opens, too.
//
// Each one that opens has to find the state that the operations leave up to one of
// them, with every one that was acknowledged and every one that an earlier process
// had found.

// cutCounts is what happened in one seed, or in all of them.
type cutCounts struct {
	acked, checkpoints          int
	kills, cuts, endedInTheOpen int
	losses                      int // the cuts that took something
	holes                       int // the ones that left a hole in a file
}

func runCutSeed(t *testing.T, seed uint64) cutCounts {
	t.Helper()
	const ids = 40 // few, so that a start is quick and most writes replace a vector
	rng := opsRNG(seed ^ 0x90E72C0790E72C07)
	compaction := []CompactionPolicy{DefaultCompactionPolicy, {Factor: 0.5, MinFloor: 15}}[seed%2]
	segment := []int64{defaultSegmentBytes, 2 << 10, 600}[(seed/2)%3]

	dir := t.TempDir()
	var disk *faultio.Disk
	powerOn := func() {
		disk = faultio.NewDisk()
		disk.LoseNames()
		disk.LeaveHoles(rng)
		disk.SkipRealSync()
	}
	powerOn()
	defer func() { _ = disk.Crash(faultio.LoseAllUnsynced()) }() // it closes every file

	var counts cutCounts
	acked, asked := uint64(0), uint64(0) // the last operation of each kind
	for process := range 60 {
		left, ended := 1+rng.IntN(40), false // the syncs that it has before its end
		if rng.IntN(4) == 0 {
			left = 1 + rng.IntN(6) // while it opens, or soon after
		}
		atSync := func() bool {
			left--
			ended = ended || left == 0
			return ended
		}
		db, err := openWith(dir, vector.CosineDistance, FsyncAlways, seed, compaction, faultio.KilledAtSync(disk.Opener(), atSync))
		switch {
		case ended:
			counts.endedInTheOpen++
		case err != nil:
			t.Fatalf("seed %d, process %d: the database does not open: %v", seed, process, err)
		default:
			db.wal.segmentBytes = segment
			held, err := powerState(db, seed, ids)
			if err != nil || held < acked || held > asked {
				t.Fatalf("seed %d, process %d: it found %d operations, when %d were acknowledged and %d were asked for: %v", seed, process, held, acked, asked, err)
			}
			acked, asked = held, held
			ops := newPowerOps(seed, ids)
			for ops.n < held {
				ops.next()
			}
			for err == nil {
				if rng.IntN(12) == 0 {
					counts.checkpoints++
					if err = db.Checkpoint(); err != nil {
						break
					}
				}
				id, data := ops.next()
				asked = ops.n
				if data == nil {
					err = db.Delete(id)
				} else {
					err = db.Upsert(vector.Vector{ID: id, Data: data})
				}
				if err == nil {
					acked = asked
				}
			}
			if !ended {
				t.Fatalf("seed %d, process %d: after operation %d: %v", seed, process, asked, err)
			}
		}
		if rng.IntN(2) == 0 {
			counts.kills++ // and what it had not synced waits in the memory of the machine
			continue
		}
		counts.cuts++
		if err := disk.Crash(faultio.LoseSuffixAt(rng)); err != nil {
			t.Fatalf("seed %d, process %d: cut the power: %v", seed, process, err)
		}
		if disk.BytesCut() > 0 {
			counts.losses++
		}
		if disk.Holes() > 0 {
			counts.holes++
		}
		powerOn()
	}
	counts.acked = int(acked)
	return counts
}

// TestPowerDST_Seeded runs 100 seeds of that, or 40 with -short. Enough has to
// happen in them: each count has a floor, at about half of what the seeds give.
func TestPowerDST_Seeded(t *testing.T) {
	seeds := 100
	if testing.Short() {
		seeds = 40
	}
	var sum cutCounts
	for seed := 1; seed <= seeds; seed++ {
		c := runCutSeed(t, uint64(seed))
		sum.acked += c.acked
		sum.checkpoints += c.checkpoints
		sum.kills += c.kills
		sum.cuts += c.cuts
		sum.endedInTheOpen += c.endedInTheOpen
		sum.losses += c.losses
		sum.holes += c.holes
	}
	t.Logf("power DST: seeds=%d acked=%d checkpoints=%d kills=%d cuts=%d endedInTheOpen=%d losses=%d holes=%d",
		seeds, sum.acked, sum.checkpoints, sum.kills, sum.cuts, sum.endedInTheOpen, sum.losses, sum.holes)
	for _, f := range []struct {
		what       string
		got, floor int // in all the seeds, and what each of them has to give
	}{
		{"acknowledged operations", sum.acked, 200},
		{"checkpoints", sum.checkpoints, 18},
		{"processes killed", sum.kills, 15},
		{"cuts of the power", sum.cuts, 15},
		{"processes that ended while they opened the database", sum.endedInTheOpen, 8},
		{"cuts that took something", sum.losses, 9},
		{"cuts that left a hole in a file", sum.holes, 2},
	} {
		if f.got < f.floor*seeds {
			t.Errorf("%s: %d in %d seeds, and the floor is %d", f.what, f.got, seeds, f.floor*seeds)
		}
	}
}
