package persist

import (
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"testing"

	"naylamp/engine/faultio"
	"naylamp/engine/faultio/drive"
)

// TestDrive_EveryAcknowledgedOperationIsThere runs the writer of power_test.go
// over a real file system, on a drive that loses its cache with the power, and
// takes the power at many moments of that run. Each time the database has to
// open, and to be as its operations leave it up to one of them, with every one
// that was acknowledged by then. gate/persist.sh does the same on real
// machines, whose disks keep their cache when the power of the machine is cut.
//
// Without its syncs the same database has to lose some, or not to open.
func TestDrive_EveryAcknowledgedOperationIsThere(t *testing.T) {
	drive.Each(t, 6, func(t *testing.T, kind string, seeds uint64) {
		moments, cached := 0, 0
		for seed := range seeds {
			m, c, wrong := cutDrive(t, kind, seed, 150, faultio.OSOpener)
			moments, cached = moments+m, cached+c
			for _, what := range wrong {
				t.Errorf("seed %d, %s", seed, what)
			}
		}
		t.Logf("drive: %s, seeds=%d operations=%d moments=%d cached=%d", kind, seeds, 150*seeds, moments, cached)
		if cached < moments/4 {
			t.Errorf("the cache had something at %d of %d moments, want a quarter of them", cached, moments)
		}
		if _, _, wrong := cutDrive(t, kind, 0, 150, faultio.DeafBarrier(faultio.OSOpener)); len(wrong) == 0 {
			t.Error("without its syncs the database lost nothing, so this test would not see it")
		}
	})
}

// cutDrive runs that many operations of a seed over a new drive, and opens what
// is left after the power goes, at some thirty moments. It returns how many
// they were, at how many of them the cache had something, and what was wrong.
func cutDrive(t *testing.T, kind string, seed, operations uint64, open faultio.Opener) (moments, cached int, wrong []string) {
	t.Helper()
	log := &drive.Log{}
	d := drive.New(t, log, kind)
	// The end of a process closes its files, and the writer does not.
	var files []faultio.File
	keep := func(path string, flag int, perm os.FileMode) (faultio.File, error) {
		f, err := open(path, flag, perm)
		if err == nil {
			files = append(files, f)
		}
		return f, err
	}
	acked := []int{log.Now()} // the moment when each operation was acknowledged
	err := powerArms["always"].powerWrite(filepath.Join(d.Dir(), "db"), seed, keep, func(what string, _ uint64) {
		if what == "ack" {
			acked = append(acked, log.Now())
		}
	}, until(operations))
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		_ = f.Close() // some are closed already
	}
	begin, end := acked[0], log.Now()
	d.Close()

	rng := rand.New(rand.NewPCG(seed, 1)) //nolint:gosec // a seeded generator, for a cut that can be made again
	for moment := begin; moment <= end; moment += 1 + rng.IntN(max(1, (end-begin)/15)) {
		n := uint64(0) // how many were acknowledged by then
		for n < operations && acked[n+1] <= moment {
			n++
		}
		moments++
		if d.Left(moment, rng, func(dir string) {
			held, err := powerHeld(filepath.Join(dir, "db"), seed)
			if err != nil || held < n || held > n+1 {
				wrong = append(wrong, fmt.Sprintf("moment %d: %d operations were acknowledged and it holds %d: %v", moment, n, held, err))
			}
		}) {
			cached++
		}
	}
	return moments, cached, wrong
}
