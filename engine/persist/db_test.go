package persist

import (
	"math/rand/v2"
	"reflect"
	"slices"
	"testing"

	"naylamp/engine/vector"
)

// insertRandom inserts n deterministic random vectors into the db.
func insertRandom(t *testing.T, db *DB, n, dim int, seed uint64) {
	t.Helper()
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for reproducible test data, not security
	for i := 0; i < n; i++ {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		if err := db.Upsert(vector.Vector{ID: uint64(i + 1), Data: data}); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
}

// makeQueries builds q deterministic random query vectors.
func makeQueries(q, dim int, seed uint64) [][]float32 {
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for reproducible test data, not security
	queries := make([][]float32, q)
	for i := range queries {
		query := make([]float32, dim)
		for j := range query {
			query[j] = float32(rng.NormFloat64())
		}
		queries[i] = query
	}
	return queries
}

// TestDB_RecoversAfterReopen checks that data written to a DB survives closing
// and reopening. It inserts vectors, records query answers, closes the DB,
// reopens it (triggering recovery from the WAL), and verifies the recovered DB
// answers identically and reports the same size.
func TestDB_RecoversAfterReopen(t *testing.T) {
	const (
		n    = 800
		dim  = 32
		k    = 10
		seed = 7
	)
	dir := t.TempDir()

	db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	insertRandom(t, db, n, dim, seed)

	queries := makeQueries(20, dim, 999)
	want := make([][]vector.Neighbor, len(queries))
	for i, q := range queries {
		want[i] = db.Search(q, k)
	}
	beforeLen := db.Len()

	if err := db.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen: recovery replays the WAL and rebuilds the state.
	db2, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer func() { _ = db2.Close() }()

	if db2.Len() != beforeLen {
		t.Fatalf("len after recovery: got %d want %d", db2.Len(), beforeLen)
	}
	for i, q := range queries {
		got := db2.Search(q, k)
		if len(got) != len(want[i]) {
			t.Fatalf("query %d: len got %d want %d", i, len(got), len(want[i]))
		}
		for j := range want[i] {
			if got[j].ID != want[i][j].ID {
				t.Fatalf("query %d pos %d: id got %d want %d", i, j, got[j].ID, want[i][j].ID)
			}
		}
	}
}

// TestDB_RecoversWithCheckpoint verifies recovery from a snapshot plus WAL tail:
// some vectors are captured by a checkpoint, more are written after it, and the
// reopened DB must contain both sets.
func TestDB_RecoversWithCheckpoint(t *testing.T) {
	const (
		dim  = 16
		k    = 10
		seed = 3
	)
	dir := t.TempDir()

	db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("open: %v", err)
	}

	// First batch, then checkpoint (snapshot + WAL truncation).
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for reproducible test data, not security
	const firstBatch = 300
	for i := 1; i <= firstBatch; i++ {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		if err := db.Upsert(vector.Vector{ID: uint64(i), Data: data}); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
	if err := db.Checkpoint(); err != nil {
		t.Fatalf("checkpoint: %v", err)
	}

	// Second batch after the checkpoint (these live only in the WAL tail).
	const secondBatch = 200
	for i := firstBatch + 1; i <= firstBatch+secondBatch; i++ {
		data := make([]float32, dim)
		for j := range data {
			data[j] = float32(rng.NormFloat64())
		}
		if err := db.Upsert(vector.Vector{ID: uint64(i), Data: data}); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
	total := firstBatch + secondBatch
	if db.Len() != total {
		t.Fatalf("len before close: got %d want %d", db.Len(), total)
	}
	if err := db.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen: recovery must combine snapshot (first batch) + WAL tail (second).
	db2, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer func() { _ = db2.Close() }()

	if db2.Len() != total {
		t.Fatalf("len after recovery: got %d want %d", db2.Len(), total)
	}
}

// TestDB_DeleteSurvivesRecovery checks that a delete is durable: a vector
// removed before shutdown stays removed after recovery.
func TestDB_DeleteSurvivesRecovery(t *testing.T) {
	const (
		dim  = 8
		seed = 11
	)
	dir := t.TempDir()

	db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	// Insert 10 vectors, then delete id 5.
	for i := 1; i <= 10; i++ {
		v := vector.Vector{ID: uint64(i), Data: makeVec(uint64(i), dim).Data}
		if err := db.Upsert(v); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
	if err := db.Delete(5); err != nil {
		t.Fatalf("delete: %v", err)
	}
	beforeLen := db.Len()
	if err := db.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen: id 5 must still be gone.
	db2, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer func() { _ = db2.Close() }()

	if db2.Len() != beforeLen {
		t.Fatalf("len after recovery: got %d want %d", db2.Len(), beforeLen)
	}
	if db2.Len() != 9 {
		t.Fatalf("expected 9 vectors after deleting 1 of 10, got %d", db2.Len())
	}
	// The count is the same if one of the others was lost and id 5 came back.
	for id := uint64(1); id <= 10; id++ {
		if _, gerr := db2.store.Get(id); (gerr == nil) != (id != 5) {
			t.Errorf("id %d after recovery: %v", id, gerr)
		}
	}
}

// TestDB_Idempotent recovers the same database again and again, with everything in
// the log and with a part of it in a snapshot. Each recovery has to give the same
// vectors and the same graph as the first, with no record applied twice.
func TestDB_Idempotent(t *testing.T) {
	const (
		dim           = 8
		seed          = 21
		before, after = 100, 30 // the records before the checkpoint, and after it
	)
	for _, checkpoint := range []bool{false, true} {
		dir := t.TempDir()
		db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		insertRandom(t, db, before, dim, seed)
		replayed := before + after
		if checkpoint {
			replayed = after
			if err := db.Checkpoint(); err != nil {
				t.Fatalf("checkpoint: %v", err)
			}
		}
		// Some ids are written again with another vector, and some are deleted.
		for id := uint64(1); id <= after; id++ {
			if id%3 == 0 {
				err = db.Delete(id)
			} else {
				err = db.Upsert(makeVec(id, dim))
			}
			if err != nil {
				t.Fatalf("id %d: %v", id, err)
			}
		}
		want := db.store.IDs()
		if err := db.Close(); err != nil {
			t.Fatalf("close: %v", err)
		}

		first, err := Recover(dir, vector.CosineDistance, seed)
		if err != nil {
			t.Fatalf("recover: %v", err)
		}
		if got := first.Store.IDs(); !slices.Equal(got, want) {
			t.Fatalf("checkpoint %v: ids %v came back, want %v", checkpoint, got, want)
		}
		if first.ReplayedRecords != replayed {
			t.Fatalf("checkpoint %v: %d records were replayed, want %d", checkpoint, first.ReplayedRecords, replayed)
		}
		for again := 0; again < 3; again++ {
			// Opening the database, and not only reading it, must change nothing.
			db, err := Open(dir, vector.CosineDistance, FsyncAlways, seed)
			if err != nil {
				t.Fatalf("open again: %v", err)
			}
			if !reflect.DeepEqual(db.index.Export(), first.Index.Export()) || !slices.Equal(db.store.IDs(), want) {
				t.Fatalf("checkpoint %v: recovery %d gave another state", checkpoint, again+2)
			}
			if err := db.Close(); err != nil {
				t.Fatalf("close again: %v", err)
			}
		}
	}
}

// TestDB_EmptyDir checks that opening a fresh directory yields an empty,
// functional database.
func TestDB_EmptyDir(t *testing.T) {
	dir := t.TempDir()
	db, err := Open(dir, vector.CosineDistance, FsyncAlways, 1)
	if err != nil {
		t.Fatalf("open empty: %v", err)
	}
	defer func() { _ = db.Close() }()

	if db.Len() != 0 {
		t.Fatalf("expected empty db, got len %d", db.Len())
	}
	// It must accept inserts.
	if err := db.Upsert(vector.Vector{ID: 1, Data: []float32{1, 2, 3, 4}}); err != nil {
		t.Fatalf("upsert into empty: %v", err)
	}
	if db.Len() != 1 {
		t.Fatalf("expected len 1 after insert, got %d", db.Len())
	}
}
