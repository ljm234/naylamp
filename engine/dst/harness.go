// Package dst runs deterministic simulation tests against the Naylamp engine.
// A seeded random stream drives a long, mixed sequence of upserts, deletes and
// queries while an in-memory oracle tracks what the engine should contain and
// answer, and from time to time the engine is queried for every id of the
// oracle. Because the randomness is seeded, any failure is exactly reproducible
// by re-running with the same seed.
package dst

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"hash"
	"math"
	"math/rand/v2"
	"slices"

	"naylamp/engine/naylamp"
	"naylamp/engine/vector"
)

// oracle is the "source of truth": a plain map mirroring what the engine is
// expected to hold. The simulation updates the oracle alongside every engine
// operation, then checks that the engine agrees with it. Think of it as a
// ledger kept by hand and compared against the real system.
type oracle struct {
	// vectors maps id -> the data we last upserted for it.
	vectors map[uint64][]float32
}

// newOracle returns an empty oracle.
func newOracle() *oracle {
	return &oracle{
		vectors: make(map[uint64][]float32),
	}
}

// upsert records that an id now holds the given data.
func (o *oracle) upsert(id uint64, data []float32) {
	o.vectors[id] = data
}

// delete records that an id is gone.
func (o *oracle) delete(id uint64) {
	delete(o.vectors, id)
}

// has reports whether the oracle currently expects this id to exist.
func (o *oracle) has(id uint64) bool {
	_, ok := o.vectors[id]
	return ok
}

// count returns how many ids the oracle expects to exist.
func (o *oracle) count() int {
	return len(o.vectors)
}

// ids returns all ids the oracle currently holds, in ascending order. A caller
// that stops at the first id it finds wrong, as checkReachability does, puts
// that id in its message, and with the order of a map the message would change
// from run to run of the same seed.
func (o *oracle) ids() []uint64 {
	out := make([]uint64, 0, len(o.vectors))
	for id := range o.vectors {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

// nearest returns the distances from a query to the k vectors that are nearest to
// it, or to all of them when there are fewer, in ascending order.
func (o *oracle) nearest(query []float32, k int) []float32 {
	out := make([]float32, 0, len(o.vectors))
	for _, data := range o.vectors {
		out = append(out, vector.CosineDistance(query, data))
	}
	slices.Sort(out)
	return out[:min(k, len(out))]
}

// Mix says how often each kind of operation comes, as parts of their sum.
type Mix struct{ Upserts, Deletes, Queries int }

// Config controls one simulation run.
type Config struct {
	Seed       uint64 // makes the run reproducible
	Steps      int    // how many random operations to perform
	Mix        Mix    // how many of them are of each kind
	Dim        int    // vector dimensionality
	MaxID      int    // ids are drawn from [1, MaxID], so deletes/re-inserts collide
	MaxK       int    // a query asks for 1 to MaxK neighbors, so a mix with queries needs it
	CheckEvery int    // run invariant checks every N steps
}

// Outcome is what a run did and what the engine answered, so that two runs can be
// compared.
type Outcome struct {
	Upserts, Deletes, Queries int
	Answers                   [sha256.Size]byte // the sum of every answer, in order
}

// answers adds up what the engine answers.
type answers struct{ hash.Hash }

func (a answers) add(v ...uint64) {
	for _, x := range v {
		_ = binary.Write(a, binary.LittleEndian, x) // a hash takes every write
	}
}

// Run executes one deterministic simulation. It drives the engine through Steps
// random operations chosen by a seeded RNG, mirrors each change in the oracle,
// compares the answer of each query with it, and periodically verifies
// invariants. It returns an error the moment one of them is violated; because
// the RNG is seeded, that failure reproduces exactly on a re-run with the same
// Config.
func Run(cfg Config) (Outcome, error) {
	var out Outcome
	rng := rand.New(rand.NewPCG(cfg.Seed, 0)) //nolint:gosec // deterministic RNG is the whole point of DST

	eng := naylamp.New()
	col, err := eng.CreateCollection("sim", cfg.Dim, vector.CosineDistance, cfg.Seed)
	if err != nil {
		return out, fmt.Errorf("setup: %w", err)
	}
	orc := newOracle()
	said := answers{sha256.New()}

	for step := range cfg.Steps {
		// Pick an id in [1, MaxID]. rng.IntN(cfg.MaxID) is in [0, MaxID) and
		// MaxID is a small positive test parameter, so the +1 result is always
		// a small positive value that fits in uint64 without overflow.
		id := uint64(rng.IntN(cfg.MaxID) + 1) //nolint:gosec // value is small and positive by construction

		switch op := rng.IntN(cfg.Mix.Upserts + cfg.Mix.Deletes + cfg.Mix.Queries); {
		case op < cfg.Mix.Upserts:
			out.Upserts++
			data := randomVector(rng, cfg.Dim)
			if err := col.Upsert(id, data); err != nil {
				return out, fmt.Errorf("step %d: upsert id %d: %w", step, id, err)
			}
			orc.upsert(id, data)

		case op < cfg.Mix.Upserts+cfg.Mix.Deletes:
			out.Deletes++
			err := col.Delete(id)
			if orc.has(id) {
				// The oracle expected it to exist, so delete must succeed.
				if err != nil {
					return out, fmt.Errorf("step %d: delete existing id %d failed: %w", step, id, err)
				}
				orc.delete(id)
			}
			// If the oracle did not expect it, an error is fine (already gone).

		default:
			out.Queries++
			got, err := checkQuery(col, orc, randomVector(rng, cfg.Dim), rng.IntN(cfg.MaxK)+1)
			if err != nil {
				return out, fmt.Errorf("step %d: %w", step, err)
			}
			for _, nb := range got {
				said.add(nb.ID, uint64(math.Float32bits(nb.Distance)))
			}
		}

		if cfg.CheckEvery > 0 && step%cfg.CheckEvery == 0 {
			if err := checkInvariants(col, orc); err != nil {
				return out, fmt.Errorf("step %d: %w", step, err)
			}
		}
	}

	// Final check after all steps.
	said.Sum(out.Answers[:0])
	return out, checkInvariants(col, orc)
}

// randomVector builds a deterministic random vector of the given dimension.
func randomVector(rng *rand.Rand, dim int) []float32 {
	data := make([]float32, dim)
	for i := range data {
		data[i] = float32(rng.NormFloat64())
	}
	return data
}
