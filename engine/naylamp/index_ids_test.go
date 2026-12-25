package naylamp

import (
	"testing"

	"naylamp/engine/vector"
)

// These tests defend Collection.IndexIDs and Collection.StoreIDs. A Collection
// writes every id to the store and to the index together and deletes it from both
// together, so through the public API the two hold the same set at all times. An
// IndexIDs that read the store would give the right answer for every sequence a
// caller can produce, and the deterministic simulation would pass all its seeds.
//
// So the two are driven apart here through the unexported fields, which a test
// in this package can reach.

// TestCollection_IndexIDsReadsTheIndexNotTheStore drives the store and the index
// apart in both directions and asserts which object each method follows. The
// collection is built through the public API first, so what diverges is a real
// collection and not a hand-assembled one.
func TestCollection_IndexIDsReadsTheIndexNotTheStore(t *testing.T) {
	e := New()
	col, err := e.CreateCollection("docs", 3, vector.CosineDistance, 7)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}
	for id := uint64(1); id <= 5; id++ {
		mustUpsert(t, col, id, []float32{float32(id), 1, 0})
	}

	if got, want := col.IndexIDs(), []uint64{1, 2, 3, 4, 5}; !sameIDs(got, want) {
		t.Fatalf("IndexIDs after five upserts = %v, want %v", got, want)
	}
	if col.Len() != 5 {
		t.Fatalf("Len after five upserts = %d, want 5", col.Len())
	}

	// Direction one: drop id 3 from the store only. The index keeps its node,
	// so an accessor that reads the index still reports 3 and one that reads
	// the store no longer does.
	if err := col.store.Delete(3); err != nil {
		t.Fatalf("store.Delete(3): %v", err)
	}
	if got, want := col.IndexIDs(), []uint64{1, 2, 3, 4, 5}; !sameIDs(got, want) {
		t.Fatalf("IndexIDs after dropping id 3 from the store = %v, want %v: the accessor is following the store", got, want)
	}
	if got, want := col.StoreIDs(), []uint64{1, 2, 4, 5}; !sameIDs(got, want) {
		t.Fatalf("StoreIDs after dropping id 3 from the store = %v, want %v", got, want)
	}
	if col.Len() != 4 {
		t.Fatalf("Len after dropping id 3 from the store = %d, want 4", col.Len())
	}

	// Direction two: drop ids 4 and 5 from the index only. The store keeps their
	// vectors, so its count does not move and the index's set does. Two are
	// dropped because with one the index and the store would hold four ids each,
	// and Len would be right whichever of them it read.
	col.index.Delete(4)
	col.index.Delete(5)
	if got, want := col.IndexIDs(), []uint64{1, 2, 3}; !sameIDs(got, want) {
		t.Fatalf("IndexIDs after dropping ids 4 and 5 from the index = %v, want %v", got, want)
	}
	if got, want := col.StoreIDs(), []uint64{1, 2, 4, 5}; !sameIDs(got, want) {
		t.Fatalf("StoreIDs after dropping ids 4 and 5 from the index = %v, want %v: the accessor is following the index", got, want)
	}
	if col.Len() != 4 {
		t.Fatalf("Len after dropping ids 4 and 5 from the index = %d, want 4: the count is following the index", col.Len())
	}
}

// TestCollection_IndexIDsIsReadOnlyAndAscending pins the two properties the
// checker leans on: the order is ascending whatever order the ids arrived in,
// inherited from Export, and the returned slice is the caller's own rather than
// the graph's.
func TestCollection_IndexIDsIsReadOnlyAndAscending(t *testing.T) {
	e := New()
	col, err := e.CreateCollection("docs", 2, vector.CosineDistance, 3)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}

	if got := col.IndexIDs(); len(got) != 0 {
		t.Fatalf("IndexIDs on an empty collection = %v, want empty", got)
	}

	// Insert out of order; the accessor must not preserve arrival order.
	for _, id := range []uint64{30, 10, 20} {
		mustUpsert(t, col, id, []float32{float32(id), 1})
	}
	if got, want := col.IndexIDs(), []uint64{10, 20, 30}; !sameIDs(got, want) {
		t.Fatalf("IndexIDs = %v, want %v ascending", got, want)
	}

	// Scribble on the result. If the accessor handed out the graph's own memory
	// instead of a copy, the next call would come back scribbled too.
	scribbled := col.IndexIDs()
	for i := range scribbled {
		scribbled[i] = 99
	}
	if got, want := col.IndexIDs(), []uint64{10, 20, 30}; !sameIDs(got, want) {
		t.Fatalf("IndexIDs after scribbling on a previous result = %v, want %v", got, want)
	}
}

// sameIDs reports whether two id slices are equal element by element.
func sameIDs(a, b []uint64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// TestCollection_IndexIDsMatchesStoreThroughThePublicAPI is the control for
// TestCollection_IndexIDsReadsTheIndexNotTheStore: whatever the two directions of surgery prove, a collection driven
// only through the API must keep the two objects in step, or the checker built
// on this accessor would go red on a healthy engine.
func TestCollection_IndexIDsMatchesStoreThroughThePublicAPI(t *testing.T) {
	e := New()
	col, err := e.CreateCollection("docs", 2, vector.CosineDistance, 11)
	if err != nil {
		t.Fatalf("CreateCollection: %v", err)
	}

	// A sequence that could separate the two objects through the API alone: an
	// id overwritten while live, one deleted and put back, and a delete of an id
	// that is already gone.
	for id := uint64(1); id <= 6; id++ {
		mustUpsert(t, col, id, []float32{float32(id), 1})
	}
	mustUpsert(t, col, 3, []float32{99, 1})
	if err := col.Delete(2); err != nil {
		t.Fatalf("Delete(2): %v", err)
	}
	if err := col.Delete(2); err == nil {
		t.Fatal("Delete(2) twice should fail the second time, got nil")
	}
	if err := col.Delete(5); err != nil {
		t.Fatalf("Delete(5): %v", err)
	}
	mustUpsert(t, col, 2, []float32{7, 1})

	want := []uint64{1, 2, 3, 4, 6}
	if got := col.IndexIDs(); !sameIDs(got, want) {
		t.Fatalf("IndexIDs = %v, want %v", got, want)
	}
	if col.Len() != len(want) {
		t.Fatalf("Len = %d, want %d", col.Len(), len(want))
	}
	// And the store holds the same ids, id by id and not just as many.
	for _, id := range want {
		if _, err := col.store.Get(id); err != nil {
			t.Errorf("store is missing id %d that the index holds: %v", id, err)
		}
	}
	if _, err := col.store.Get(5); err == nil {
		t.Error("store still holds id 5, which was deleted")
	}
}
