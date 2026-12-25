package persist

import (
	"testing"
	"time"

	"math/rand/v2"

	"naylamp/engine/vector"
)

// Sweeps the compaction Factor to gather evidence for choosing it. The MinFloor
// exists only for cold start (no snapshot yet); in steady state the ratio
// drives compaction. To measure the ratio in isolation, the sweep seeds an
// initial snapshot (so snapshotted > 0) and disables the floor, letting each
// Factor produce its own geometric compaction schedule: lower Factor compacts
// more often. A compaction is detected by the snapshot watermark advancing
// across a reopen.
//
// The number of compactions depends on the ratio alone, so each factor has to give
// the count of scheduledCompactions: 6 at f=0.5, 3 at f=1.0 and 2 at f=2.0.
//
// Limits: a Go microbenchmark on one machine with a synthetic workload, so the
// best Factor is the one for this case and not a universal one. FsyncNever
// keeps the run short and slightly favors a low Factor.

// The workload of the sweep: the vectors in the first snapshot, and the batches
// written after it, with a recovery before each one.
const (
	sweepBase     = 500
	sweepBatches  = 60
	sweepPerBatch = 150
)

// sweepPolicy compacts by the ratio alone, with the floor out of reach.
func sweepPolicy(factor float64) CompactionPolicy {
	return CompactionPolicy{Factor: factor, MinFloor: 1 << 30}
}

// scheduledCompactions follows a policy through the workload of the sweep by
// arithmetic, with no database, and returns how many compactions it asks for.
func scheduledCompactions(policy CompactionPolicy) int {
	snapshotted, replayed, count := sweepBase, 0, 0
	for range sweepBatches {
		if shouldCompact(replayed, snapshotted, policy) {
			snapshotted += replayed
			replayed = 0
			count++
		}
		replayed += sweepPerBatch
	}
	return count
}

// TestCompaction_ALowerFactorCompactsMoreOften is the arithmetic of the sweep, which
// takes no time and so runs with -short too.
func TestCompaction_ALowerFactorCompactsMoreOften(t *testing.T) {
	for _, c := range []struct {
		factor float64
		want   int
	}{{0.5, 6}, {1.0, 3}, {2.0, 2}} {
		if got := scheduledCompactions(sweepPolicy(c.factor)); got != c.want {
			t.Errorf("a factor of %.1f asks for %d compactions, want %d", c.factor, got, c.want)
		}
	}
}

type sweepResult struct {
	factor          float64
	compactions     int
	totalRecoveryNS int64
	totalCompactNS  int64
}

func TestCompactionSweep(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping compaction sweep in -short mode")
	}

	const (
		dim  = 32
		seed = 1234
	)
	factors := []float64{0.5, 1.0, 2.0}

	results := make([]sweepResult, 0, len(factors))
	for _, f := range factors {
		results = append(results, runSweepForFactor(t, f, dim, seed))
	}

	t.Log("=== COMPACTION FACTOR SWEEP (ratio-driven, floor disabled) ===")
	t.Logf("workload: base=%d + %d batches x %d = %d total, dim=%d, seed=%d",
		sweepBase, sweepBatches, sweepPerBatch, sweepBase+sweepBatches*sweepPerBatch, dim, seed)
	t.Log("factor | compactions | total_recovery_ms | total_compact_ms | combined_ms")
	for _, r := range results {
		recMS := float64(r.totalRecoveryNS) / 1e6
		compMS := float64(r.totalCompactNS) / 1e6
		t.Logf("%.1f    | %d           | %.1f              | %.1f             | %.1f",
			r.factor, r.compactions, recMS, compMS, recMS+compMS)
	}

	for _, r := range results {
		if want := scheduledCompactions(sweepPolicy(r.factor)); r.compactions != want {
			t.Errorf("with a factor of %.1f the database compacted %d times, and the policy asks for %d", r.factor, r.compactions, want)
		}
	}
}

func runSweepForFactor(t *testing.T, factor float64, dim int, seed uint64) sweepResult {
	t.Helper()
	dir := t.TempDir()
	policy := sweepPolicy(factor)

	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for reproducible sweep, not security
	res := sweepResult{factor: factor}
	nextID := uint64(1)

	// Seed phase: write the base and checkpoint manually so a snapshot exists
	// (in steady state a snapshot always exists; the floor only covers cold
	// start, which is not what this experiment measures).
	db0, err := OpenWithPolicy(dir, vector.CosineDistance, FsyncNever, seed, policy)
	if err != nil {
		t.Fatalf("factor %.1f: seed open: %v", factor, err)
	}
	for i := 0; i < sweepBase; i++ {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		if uerr := db0.Upsert(vector.Vector{ID: nextID, Data: data}); uerr != nil {
			t.Fatalf("factor %.1f: seed upsert: %v", factor, uerr)
		}
		nextID++
	}
	if cerr := db0.Checkpoint(); cerr != nil {
		t.Fatalf("factor %.1f: seed checkpoint: %v", factor, cerr)
	}
	if cerr := db0.Close(); cerr != nil {
		t.Fatalf("factor %.1f: seed close: %v", factor, cerr)
	}

	for b := 0; b < sweepBatches; b++ {
		wmBefore := manifestWatermark(t, dir)
		start := time.Now()
		db, err := OpenWithPolicy(dir, vector.CosineDistance, FsyncNever, seed, policy)
		if err != nil {
			t.Fatalf("factor %.1f batch %d: open: %v", factor, b, err)
		}
		elapsed := time.Since(start).Nanoseconds()

		wmAfter := manifestWatermark(t, dir)
		if wmAfter > wmBefore {
			res.compactions++
			res.totalCompactNS += elapsed
		} else {
			res.totalRecoveryNS += elapsed
		}

		for i := 0; i < sweepPerBatch; i++ {
			data := make([]float32, dim)
			for j := range data {
				data[j] = float32(rng.NormFloat64())
			}
			if uerr := db.Upsert(vector.Vector{ID: nextID, Data: data}); uerr != nil {
				t.Fatalf("factor %.1f batch %d: upsert: %v", factor, b, uerr)
			}
			nextID++
		}
		if cerr := db.Close(); cerr != nil {
			t.Fatalf("factor %.1f batch %d: close: %v", factor, b, cerr)
		}
	}
	return res
}

// manifestWatermark returns the snapshot watermark on disk, or 0 if none.
func manifestWatermark(t *testing.T, dir string) uint64 {
	t.Helper()
	m, ok, err := ReadManifest(dir)
	if err != nil {
		t.Fatalf("read the manifest: %v", err)
	}
	if !ok {
		return 0
	}
	return m.SnapshotLSN
}
