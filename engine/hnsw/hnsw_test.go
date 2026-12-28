package hnsw

import (
	"math"
	"math/rand/v2"
	"runtime"
	"testing"

	"naylamp/engine/vector"
)

// buildStoreAndIndex creates a store and an HNSW index wired together, both
// using cosine distance, and inserts the given vectors into both.
func buildStoreAndIndex(t *testing.T, vecs []vector.Vector, seed uint64) (*vector.Store, *Index) {
	t.Helper()
	store := vector.NewStore()
	idx := NewIndex(DefaultParams(), vector.CosineDistance, func(id uint64) ([]float32, bool) {
		v, err := store.Get(id)
		if err != nil {
			return nil, false
		}
		return v.Data, true
	}, seed)

	for _, v := range vecs {
		if err := store.Insert(v); err != nil {
			t.Fatalf("store insert: %v", err)
		}
		if err := idx.Insert(v.ID); err != nil {
			t.Fatalf("index insert: %v", err)
		}
	}
	return store, idx
}

// TestHNSW_FindsObviousNeighbor: a query identical to one stored vector should
// return that vector as the closest.
func TestHNSW_FindsObviousNeighbor(t *testing.T) {
	vecs := []vector.Vector{
		{ID: 1, Data: []float32{1, 0, 0}},
		{ID: 2, Data: []float32{0, 1, 0}},
		{ID: 3, Data: []float32{0, 0, 1}},
	}
	_, idx := buildStoreAndIndex(t, vecs, 42)

	got := idx.Search([]float32{1, 0, 0}, 1)
	if len(got) != 1 {
		t.Fatalf("got %d results, want 1", len(got))
	}
	if got[0].ID != 1 {
		t.Errorf("closest = id %d, want id 1", got[0].ID)
	}
}

// TestHNSW_RecallVsBruteForce: the heart of the test. Insert many random
// vectors, then for several queries compare HNSW's top-10 against the exact
// brute-force top-10. We measure recall: the fraction of true neighbors HNSW
// finds. HNSW is approximate, so we expect high (but not necessarily perfect)
// recall.
func TestHNSW_RecallVsBruteForce(t *testing.T) {
	const (
		n      = 500
		dim    = 32
		k      = 10
		nQuery = 20
	)
	rng := rand.New(rand.NewPCG(1, 2)) //nolint:gosec // deterministic RNG for test data

	// Generate random vectors.
	vecs := make([]vector.Vector, n)
	for i := range vecs {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		vecs[i] = vector.Vector{ID: uint64(i + 1), Data: data}
	}

	store, idx := buildStoreAndIndex(t, vecs, 7)

	var totalHits int
	for range nQuery {
		query := make([]float32, dim)
		for j := range query {
			query[j] = float32(rng.NormFloat64())
		}

		// Ground truth: exact top-k from the brute-force store.
		truth := store.Search(query, k, vector.CosineDistance)
		truthSet := make(map[uint64]bool)
		for _, tn := range truth {
			truthSet[tn.ID] = true
		}

		// HNSW's answer.
		got := idx.Search(query, k)
		for _, gn := range got {
			if truthSet[gn.ID] {
				totalHits++
			}
		}
	}

	recall := float64(totalHits) / float64(nQuery*k)
	t.Logf("recall@%d over %d queries = %.3f", k, nQuery, recall)

	// 0.95 is the floor of recall@10 against brute force that the index claims.
	// This seed gives 1.000. The floor is the number claimed and not the one
	// measured, which any change would break.
	if recall < 0.95 {
		t.Errorf("recall = %.3f, want >= 0.95", recall)
	}
}

// TestHNSW_ALargeKTakesNoMemory asks a small index for more neighbors than any
// memory holds. The k of a search comes from a client.
func TestHNSW_ALargeKTakesNoMemory(t *testing.T) {
	_, idx := buildStoreAndIndex(t, []vector.Vector{{ID: 1, Data: []float32{1, 0}}, {ID: 2, Data: []float32{0, 1}}}, 1)
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	got := idx.Search([]float32{1, 0}, math.MaxInt)
	runtime.ReadMemStats(&after)
	if len(got) != 2 {
		t.Errorf("%d neighbors, want 2", len(got))
	}
	if took := after.TotalAlloc - before.TotalAlloc; took > 1<<20 {
		t.Errorf("a search over 2 vectors took %d bytes", took)
	}
}

// TestHNSW_TheNeighborsComeInOrder asks for fewer neighbors than there are, for as
// many, and for more. Each answer has as many as it can, every one once, and each
// at least as far as the one before it. Two vectors in three point the same way
// as another one, so there are ties.
func TestHNSW_TheNeighborsComeInOrder(t *testing.T) {
	const n, dim = 300, 8
	rng := rand.New(rand.NewPCG(5, 0)) //nolint:gosec // deterministic RNG for reproducible test data, not security
	vecs := make([]vector.Vector, n)
	for i := range vecs {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
			if i%3 != 0 {
				data[j] = vecs[i-i%3].Data[j] * 2
			}
		}
		vecs[i] = vector.Vector{ID: uint64(i + 1), Data: data}
	}
	store, idx := buildStoreAndIndex(t, vecs, 5)
	for range 20 {
		query := make([]float32, dim)
		for j := range query {
			query[j] = float32(rng.NormFloat64())
		}
		for _, k := range []int{1, 10, n, n + 1, 2 * n} {
			got := idx.Search(query, k)
			if want := min(k, n); len(got) != want {
				t.Fatalf("k=%d: %d neighbors, want %d", k, len(got), want)
			}
			seen := make(map[uint64]bool, len(got))
			for i, nb := range got {
				if i > 0 && nb.Distance < got[i-1].Distance {
					t.Fatalf("k=%d: neighbor %d is at %v, nearer than the one before it at %v", k, i, nb.Distance, got[i-1].Distance)
				}
				if seen[nb.ID] {
					t.Fatalf("k=%d: id %d came twice", k, nb.ID)
				}
				seen[nb.ID] = true
				v, err := store.Get(nb.ID)
				if err != nil {
					t.Fatalf("k=%d: %v", k, err)
				}
				if d := vector.CosineDistance(query, v.Data); math.Abs(float64(d-nb.Distance)) > 1e-5 {
					t.Fatalf("k=%d: id %d is at %v and came with %v", k, nb.ID, d, nb.Distance)
				}
			}
		}
	}
}

// TestCosineDistanceWithNorms compares the distance that the index takes from the
// norms it keeps with the one of vector.CosineDistance, from each random vector to
// another one, to itself and to its opposite. The norms are kept in 32 bits, so the
// two differ a little, and neither may leave the range from 0 to 2.
func TestCosineDistanceWithNorms(t *testing.T) {
	vecs := makeRandomVectors(500, 64, 1)
	for i := range vecs {
		a := vecs[i].Data
		opposite := make([]float32, len(a))
		for j := range a {
			opposite[j] = -a[j]
		}
		for _, b := range [][]float32{vecs[(i+1)%len(vecs)].Data, a, opposite} {
			got, want := cosineDistanceWithNorms(a, b, computeNorm(a), computeNorm(b)), vector.CosineDistance(a, b)
			if math.Abs(float64(got-want)) > 1e-6 || got < 0 || got > 2 {
				t.Fatalf("vector %d: the distance is %v, and vector.CosineDistance gives %v", i, got, want)
			}
		}
	}
}
