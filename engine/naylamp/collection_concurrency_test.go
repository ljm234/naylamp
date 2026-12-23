package naylamp

import (
	"errors"
	"sync"
	"testing"

	"naylamp/engine/hnsw"
	"naylamp/engine/vector"
)

// TestCollection_UpsertAndDeleteAreAtomicAcrossTheWindow checks that the
// operations of a Collection are atomic against each other, so that a Delete
// cannot land inside an Upsert.
//
// The interleaving is forced, because what can break here is not a data race.
// The store and the index each have a mutex, so every access is protected and
// the race detector has nothing to find. What can break is an operation over
// the two. The test stops the execution after vectorData has read the data of
// the id from the store and before hnsw.Insert takes idx.mu. For that it builds
// the collection by hand, with a vectorData that closes one channel the first
// time it is called for that id and then waits on another. There are no sleeps.
//
// With the lock in place, TryLock from the goroutine of the test fails while
// the Upsert holds it. After the release the Upsert ends before the Delete
// starts, so the final state is known: every id of the index is in the store,
// every id of the store is in the index, and the deleted id is in neither.
// Without the calls to Lock and RLock in operations.go the test fails, because
// the index keeps the id after the store has let it go.
//
// This test does not see a lock taken too late, after store.Insert.
// TestCollection_NoReaderCanSeeTheStoreAheadOfTheIndex in
// collection_window_test.go does, and the comment there has the table of
// what each one catches.
func TestCollection_UpsertAndDeleteAreAtomicAcrossTheWindow(t *testing.T) {
	const target uint64 = 7

	store := vector.NewStore()
	armed := make(chan struct{})
	release := make(chan struct{})
	var armOnce, releaseOnce sync.Once
	defer releaseOnce.Do(func() { close(release) })

	targetCalls := 0
	index := hnsw.NewIndex(hnsw.DefaultParams(), vector.CosineDistance, func(id uint64) ([]float32, bool) {
		v, err := store.Get(id)
		if err != nil {
			return nil, false
		}
		if id == target {
			targetCalls++
			armOnce.Do(func() {
				close(armed)
				<-release
			})
		}
		return v.Data, true
	}, 1)
	c := &Collection{name: "probe", dim: 3, store: store, index: index, metric: vector.CosineDistance}

	live := []uint64{1, 2, 3}
	mustUpsert(t, c, 1, []float32{1, 0, 0})
	mustUpsert(t, c, 2, []float32{0, 1, 0})
	mustUpsert(t, c, 3, []float32{0, 0, 1})

	var wg sync.WaitGroup
	var upErr, delErr error
	wg.Add(1)
	go func() {
		defer wg.Done()
		upErr = c.Upsert(target, []float32{1, 1, 1})
	}()

	<-armed // the Upsert is parked inside the measured window

	delCompleted := make(chan struct{})
	wg.Add(1)
	go func() {
		defer wg.Done()
		delErr = c.Delete(target)
		close(delCompleted)
	}()

	// While the Upsert is parked, the write lock must be observably held. That
	// TryLock is the deterministic half of this check: it fails if and only if
	// another goroutine holds the lock.
	//
	// The select below only adds to it. If it catches the Delete already
	// finished, the operations are not atomic and that is a failure. Passing
	// it proves nothing on its own, because the scheduler may not have
	// started that goroutine yet.
	select {
	case <-delCompleted:
		t.Errorf("Delete completed inside the Upsert window (err=%v): the operations are not atomic", delErr)
	default:
	}
	if c.mu.TryLock() {
		c.mu.Unlock()
		t.Errorf("collection mutex was not held while the Upsert sat in the window")
	}

	releaseOnce.Do(func() { close(release) })
	wg.Wait()

	if upErr != nil {
		t.Errorf("Upsert: %v", upErr)
	}
	if delErr != nil {
		t.Errorf("Delete: %v", delErr)
	}
	if targetCalls == 0 {
		t.Fatalf("the vectorData seam was never called for id %d: the test exercised nothing", target)
	}

	// The two sets, in both directions. The Delete ran after the Upsert, so the
	// live set is exactly the three ids seeded above, and the target is gone
	// from the index and from the store.
	ids := c.IndexIDs()
	inIndex := make(map[uint64]bool, len(ids))
	for _, id := range ids {
		inIndex[id] = true
		if _, err := store.Get(id); err != nil {
			t.Errorf("IndexIDs() = %v: id %d is in the index but not in the store (%v)", ids, id, err)
		}
	}
	for _, id := range live {
		if !inIndex[id] {
			t.Errorf("IndexIDs() = %v: id %d is in the store but not in the index", ids, id)
		}
	}
	if inIndex[target] {
		t.Errorf("IndexIDs() = %v: id %d is in the index after being deleted", ids, target)
	}
	if _, err := store.Get(target); !errors.Is(err, vector.ErrNotFound) {
		t.Errorf("store.Get(%d) after Delete returned %v, want vector.ErrNotFound", target, err)
	}
	if len(ids) != len(live) {
		t.Errorf("IndexIDs() = %v, want exactly %v", ids, live)
	}
	if c.Len() != len(live) {
		t.Errorf("store.Len() = %d, want %d (ids %v)", c.Len(), len(live), live)
	}

	got, err := c.Query([]float32{1, 1, 1}, 1)
	if err != nil {
		t.Fatalf("Query: %v", err)
	}
	for _, n := range got {
		if n.ID == target {
			t.Errorf("Query for the deleted id's own vector returned it: %+v", got)
		}
	}
}
