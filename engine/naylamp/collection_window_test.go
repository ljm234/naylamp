package naylamp

import (
	"sync"
	"testing"
	"time"

	"naylamp/engine/hnsw"
	"naylamp/engine/vector"
)

// TestCollection_NoReaderCanSeeTheStoreAheadOfTheIndex checks that a reader
// never finds an id in the store before it is in the index.
//
// A Collection has two objects, the store and the index, and Upsert writes both
// under one lock. Two tests watch that lock, and each one sees a mistake the
// other does not. With mutations of Upsert in operations.go:
//
//	mutation                             this test   the other test
//	no Lock at all                       green       red
//	Lock released before index.Insert    green       red
//	Lock taken after store.Insert        red         green
//	the tree as it is                    green       green
//
// The other one is TestCollection_UpsertAndDeleteAreAtomicAcrossTheWindow in
// collection_concurrency_test.go. It stops the execution inside vectorData,
// which hnsw.Insert calls, and asks whether the mutex is held there. It cannot
// see a lock taken too late, because by then the lock is held. A lock taken
// after store.Insert opens a stretch in which the store has the id and the
// index does not, and Query, IndexIDs and Len can enter it.
//
// This one takes the lock of the collection, as a reader does, and asks
// whether an Upsert that runs at the same time can still put the id in the
// store. Without any lock it stays green, because the Upsert runs straight
// through. So neither one can be removed, and
// collection_window_pair_test.go keeps them together.
//
// If the goroutine of the Upsert has not been scheduled yet, nothing is seen
// and the test passes. It can pass by mistake and cannot fail by mistake, which
// is why it looks many times and not once.
func TestCollection_NoReaderCanSeeTheStoreAheadOfTheIndex(t *testing.T) {
	const target uint64 = 7

	store := vector.NewStore()
	index := hnsw.NewIndex(hnsw.DefaultParams(), vector.CosineDistance, func(id uint64) ([]float32, bool) {
		v, err := store.Get(id)
		if err != nil {
			return nil, false
		}
		return v.Data, true
	}, 1)
	c := &Collection{name: "probe", dim: 3, store: store, index: index, metric: vector.CosineDistance}

	mustUpsert(t, c, 1, []float32{1, 0, 0})

	c.mu.Lock() // the test stands where a reader stands

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		_ = c.Upsert(target, []float32{1, 1, 1})
	}()

	// Both objects are asked, because the claim is that they disagree.
	// Export takes the lock of the index and not the one of the collection,
	// so it can be called here.
	inIndex := func() bool {
		for _, n := range index.Export().Nodes {
			if n.ID == target {
				return true
			}
		}
		return false
	}

	disagree := false
	for i := 0; i < 2000 && !disagree; i++ {
		if _, err := store.Get(target); err == nil && !inIndex() {
			disagree = true
		}
		time.Sleep(200 * time.Microsecond)
	}
	c.mu.Unlock()
	wg.Wait()

	if disagree {
		t.Errorf("with a reader holding the lock, the store held id %d while the index did not: "+
			"there is a stretch where Query, IndexIDs and Len see the two objects disagree", target)
	}
}
