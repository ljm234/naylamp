package naylamp

import (
	"errors"
	"math"
	"testing"

	"naylamp/engine/vector"
)

// TestEngine_FullLifecycle exercises the public API the way a user would:
// create a collection, insert vectors, query, and delete.
func TestEngine_FullLifecycle(t *testing.T) {
	e := New()

	col, err := e.CreateCollection("docs", 3, vector.CosineDistance, 42)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}

	// Insert three vectors.
	mustUpsert(t, col, 1, []float32{1, 0, 0})
	mustUpsert(t, col, 2, []float32{0, 1, 0})
	mustUpsert(t, col, 3, []float32{0, 0, 1})

	if col.Len() != 3 {
		t.Fatalf("Len() = %d, want 3", col.Len())
	}

	// Query: closest to [1,0,0] should be id 1.
	got, err := col.Query([]float32{1, 0, 0}, 1)
	if err != nil {
		t.Fatalf("Query: %v", err)
	}
	if len(got) != 1 || got[0].ID != 1 {
		t.Errorf("Query closest = %+v, want id 1", got)
	}

	// Delete id 1, then it must be gone from the store.
	if err := col.Delete(1); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if col.Len() != 2 {
		t.Errorf("Len() after delete = %d, want 2", col.Len())
	}
}

// TestEngine_LookupSameCollection: a collection created can be fetched by name.
func TestEngine_LookupSameCollection(t *testing.T) {
	e := New()
	created, err := e.CreateCollection("docs", 4, vector.L2Distance, 1)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}
	fetched, err := e.Collection("docs")
	if err != nil {
		t.Fatalf("Collection: %v", err)
	}
	if created != fetched {
		t.Error("fetched collection is not the same instance as created")
	}
}

// TestEngine_Errors checks the API rejects bad input as expected.
func TestEngine_Errors(t *testing.T) {
	e := New()
	col, _ := e.CreateCollection("docs", 3, vector.CosineDistance, 1)

	// What a caller got wrong says so by its type, and changes nothing.
	nan := []float32{1, 2, float32(math.NaN())}
	_, wide := col.Query([]float32{1, 2}, 1)
	_, notANumber := col.Query(nan, 1)
	_, none := col.Query([]float32{1, 2, 3}, 0)
	_, noDim := e.CreateCollection("bad", 0, vector.CosineDistance, 1)
	for _, c := range []struct {
		what string
		err  error
		is   []error
	}{
		{"Upsert with another dimension", col.Upsert(1, []float32{1, 2}), []error{ErrInvalidArgument}},
		{"Upsert with a NaN", col.Upsert(1, nan), []error{ErrInvalidArgument, vector.ErrNonFinite}},
		{"Query with another dimension", wide, []error{ErrInvalidArgument}},
		{"Query with a NaN", notANumber, []error{ErrInvalidArgument, vector.ErrNonFinite}},
		{"Query with k at 0", none, []error{ErrInvalidArgument}},
		{"CreateCollection with dim at 0", noDim, []error{ErrInvalidArgument}},
		{"Delete of an id that is not there", col.Delete(7), []error{vector.ErrNotFound}},
	} {
		for _, want := range c.is {
			if !errors.Is(c.err, want) {
				t.Errorf("%s: got %v, want %v", c.what, c.err, want)
			}
		}
	}
	if col.Len() != 0 || len(col.IndexIDs()) != 0 {
		t.Errorf("a vector that was refused is in the collection: %d in the store, %v in the index", col.Len(), col.IndexIDs())
	}

	// Duplicate collection name.
	if _, err := e.CreateCollection("docs", 3, vector.CosineDistance, 1); !errors.Is(err, ErrCollectionExists) {
		t.Errorf("duplicate create: got %v, want ErrCollectionExists", err)
	}

	// Unknown collection lookup.
	if _, err := e.Collection("ghost"); !errors.Is(err, ErrCollectionNotFound) {
		t.Errorf("unknown lookup: got %v, want ErrCollectionNotFound", err)
	}
}

// TestEngine_DropCollection drops one collection of two. Its name is free, the
// other one stays, and whoever had it can still read it.
func TestEngine_DropCollection(t *testing.T) {
	e := New()
	for _, name := range []string{"docs", "images"} {
		col, err := e.CreateCollection(name, 3, vector.CosineDistance, 1)
		if err != nil {
			t.Fatalf("CreateCollection(%s): %v", name, err)
		}
		mustUpsert(t, col, 1, []float32{1, 0, 0})
	}
	held, err := e.Collection("docs")
	if err != nil {
		t.Fatalf("Collection: %v", err)
	}
	if err := e.DropCollection("docs"); err != nil {
		t.Fatalf("DropCollection: %v", err)
	}
	if _, err := e.Collection("docs"); !errors.Is(err, ErrCollectionNotFound) {
		t.Errorf("the collection that was dropped: got %v, want ErrCollectionNotFound", err)
	}
	if err := e.DropCollection("docs"); !errors.Is(err, ErrCollectionNotFound) {
		t.Errorf("dropped twice: got %v, want ErrCollectionNotFound", err)
	}
	if _, err := e.Collection("images"); err != nil {
		t.Errorf("the other collection: %v", err)
	}
	if got, err := held.Query([]float32{1, 0, 0}, 1); err != nil || len(got) != 1 {
		t.Errorf("a query to the one that was dropped: %v and %v, want its vector", got, err)
	}
	if again, err := e.CreateCollection("docs", 3, vector.CosineDistance, 1); err != nil || again.Len() != 0 {
		t.Errorf("a new collection with the same name: %v, want an empty one", err)
	}
}

// TestCollection_QueryComesInOrder deletes some of the vectors of a collection and
// asks for fewer than are left, and for more. The answer has as many as it can,
// none of the deleted ones, and each neighbor at least as far as the one before.
func TestCollection_QueryComesInOrder(t *testing.T) {
	col, err := New().CreateCollection("docs", 3, vector.CosineDistance, 1)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}
	const written, left = 40, 30
	for id := uint64(1); id <= written; id++ {
		mustUpsert(t, col, id, []float32{1, float32((id * 17) % written), 0.5})
	}
	for id := uint64(left + 1); id <= written; id++ {
		if err := col.Delete(id); err != nil {
			t.Fatalf("Delete(%d): %v", id, err)
		}
	}
	for _, k := range []int{1, 7, left, written} {
		got, err := col.Query([]float32{1, 0, 0.5}, k)
		if err != nil || len(got) != min(k, left) {
			t.Fatalf("k=%d: %d neighbors and %v, want %d", k, len(got), err, min(k, left))
		}
		for i, nb := range got {
			if nb.ID > left {
				t.Errorf("k=%d: id %d was deleted", k, nb.ID)
			}
			if i > 0 && nb.Distance < got[i-1].Distance {
				t.Errorf("k=%d: neighbor %d is at %v, nearer than the one before it at %v", k, i, nb.Distance, got[i-1].Distance)
			}
		}
	}
}

// mustUpsert is a helper that fails the test if Upsert returns an error.
func mustUpsert(t *testing.T, c *Collection, id uint64, data []float32) {
	t.Helper()
	if err := c.Upsert(id, data); err != nil {
		t.Fatalf("Upsert(%d): %v", id, err)
	}
}

// BenchmarkCollectionQuery measures one query through the API, over the same
// number of vectors as the benchmarks of engine/hnsw.
func BenchmarkCollectionQuery(b *testing.B) {
	const n, dim, k = 5000, 64, 10
	rng := testRNG(1)
	random := func() []float32 {
		v := make([]float32, dim)
		for i := range v {
			v[i] = float32(rng.NormFloat64())
		}
		return v
	}
	col, err := New().CreateCollection("docs", dim, vector.CosineDistance, 2)
	if err != nil {
		b.Fatalf("CreateCollection: %v", err)
	}
	for id := uint64(1); id <= n; id++ {
		if err := col.Upsert(id, random()); err != nil {
			b.Fatalf("Upsert(%d): %v", id, err)
		}
	}
	query := random()
	for b.Loop() {
		if _, err := col.Query(query, k); err != nil {
			b.Fatal(err)
		}
	}
}
