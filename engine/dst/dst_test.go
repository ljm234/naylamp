package dst

import (
	"os"
	"strconv"
	"testing"
)

// TestDST_ManySeeds runs the simulation across many seeds. Each seed drives a
// long, mixed sequence of operations against the engine while checking the
// invariants. If any seed violates an invariant, the test reports exactly which
// seed failed, so the failure can be reproduced deterministically.
//
// It runs 1000 seeds by default and 40 with -short, and
// NAYLAMP_DST_SEEDS overrides the number.
func TestDST_ManySeeds(t *testing.T) {
	const (
		steps  = 2000
		dim    = 16
		maxID  = 100 // small, so upserts/deletes collide on the same ids
		checkN = 200 // verify invariants every 200 steps
	)

	numSeeds := 1000
	if testing.Short() {
		numSeeds = 40
	}
	if env := os.Getenv("NAYLAMP_DST_SEEDS"); env != "" {
		v, err := strconv.Atoi(env)
		if err != nil || v < 1 {
			t.Fatalf("NAYLAMP_DST_SEEDS=%q invalid", env)
		}
		numSeeds = v
	}

	for seed := uint64(1); seed <= uint64(numSeeds); seed++ {
		cfg := Config{
			Seed:       seed,
			Steps:      steps,
			Mix:        Mix{Upserts: 2, Deletes: 1}, // so the set tends to grow
			Dim:        dim,
			MaxID:      maxID,
			CheckEvery: checkN,
		}
		if _, err := Run(cfg); err != nil {
			t.Fatalf("seed %d failed: %v", seed, err)
		}
	}
	t.Logf("all %d seeds passed (%d steps each = %d total operations)",
		numSeeds, steps, numSeeds*steps)
}

// TestDST_QueriesAnswerExactly puts queries for random points among the writes,
// and each answer has to be the exact one. The collection grows to two thirds
// of the ids with the first mix, stays near a half with the second, and near a
// third with the last, where the graph has the most to repair for each vector
// it holds.
func TestDST_QueriesAnswerExactly(t *testing.T) {
	seeds := uint64(100)
	if testing.Short() {
		seeds = 10
	}
	for _, mix := range []Mix{
		{Upserts: 2, Deletes: 1, Queries: 1},
		{Upserts: 1, Deletes: 1, Queries: 1},
		{Upserts: 1, Deletes: 2, Queries: 1},
	} {
		var asked int
		for seed := uint64(1); seed <= seeds; seed++ {
			out, err := Run(Config{Seed: seed, Steps: 2000, Mix: mix, Dim: 16, MaxID: 100, MaxK: 12, CheckEvery: 500})
			if err != nil {
				t.Fatalf("mix %+v, seed %d: %v", mix, seed, err)
			}
			asked += out.Queries
		}
		t.Logf("mix %+v: %d queries over %d seeds, every answer exact", mix, asked, seeds)
	}
}

// TestDST_Reproducible runs one seed twice, and the engine has to answer the same
// to every query, bit by bit, or a failure could not be made again. Another seed
// has to give other answers, or the comparison would say nothing.
func TestDST_Reproducible(t *testing.T) {
	run := func(seed uint64) Outcome {
		t.Helper()
		out, err := Run(Config{Seed: seed, Steps: 1000, Mix: Mix{Upserts: 2, Deletes: 1, Queries: 1}, Dim: 16, MaxID: 50, MaxK: 10, CheckEvery: 100})
		if err != nil {
			t.Fatalf("seed %d failed: %v", seed, err)
		}
		return out
	}
	first := run(12345)
	if again := run(12345); again != first {
		t.Errorf("the same seed gave two outcomes:\n%+v\n%+v", first, again)
	}
	if other := run(12346); other.Answers == first.Answers {
		t.Errorf("two seeds gave the same answers, %x", first.Answers)
	}
}
