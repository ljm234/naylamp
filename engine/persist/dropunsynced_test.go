package persist

import (
	"errors"
	"math/rand/v2"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"naylamp/engine/faultio"
	"naylamp/engine/vector"
)

// TestCrash_AcknowledgedWritesSurvive simulates a crash by dropping the Go
// handle, and that loses nothing: WAL.Append flushes under either fsync policy,
// so the bytes are already in the operating system's page cache. It passes with
// FsyncAlways and with FsyncNever alike, so it does not defend the fsync.
//
// Here the crash is a power cut at the IO layer. Every file is cut
// back into the region past its last fsync, so all that crossed the
// barrier survives, and what came after it may or may not. A file whose
// directory was not synced after it was created is lost whole.
//
// The model has two gaps. It takes renames and removes as durable at once, so
// the fsync of the directory that has to follow them is not checked. And a
// crash always leaves a prefix of what was written, while a real drive can
// persist a later page and lose an earlier one.

// TestDropUnsynced_FsyncedWritesSurvivePowerLoss is the positive arm. Power is
// cut in the middle of the write stream, so there is genuinely unsynced data on
// the floor when the machine dies, and every write the engine acknowledged must
// still be there and still be searchable after recovery.
//
// The cut point is drawn from the unsynced region, so it usually lands inside a
// record and the torn-tail path runs for real.
func TestDropUnsynced_FsyncedWritesSurvivePowerLoss(t *testing.T) {
	const (
		seeds = 200
		dim   = 8
	)
	cutSomething := 0
	for s := uint64(1); s <= seeds; s++ {
		if runPowerLossSeed(t, s, dim, FsyncAlways) {
			cutSomething++
		}
	}
	// Without this the suite would pass against an injector that cut nothing at
	// all, which is the exact failure mode this file exists to retire.
	if cutSomething == 0 {
		t.Fatal("no seed lost a single unsynced byte: the injector removed nothing and the green is empty")
	}
	t.Logf("power cut removed unsynced bytes in %d of %d seeds, and 0 acknowledged writes were lost", cutSomething, seeds)
}

// TestDropUnsynced_WithoutFsyncAcknowledgedWritesAreLost is the red arm. The
// same sequence under an engine that never fsyncs must lose acknowledged
// writes. If this ever goes green, the layer stopped modeling the barrier and
// the positive arm above stopped meaning anything.
func TestDropUnsynced_WithoutFsyncAcknowledgedWritesAreLost(t *testing.T) {
	const dim = 8
	lostSomewhere := 0
	for s := uint64(1); s <= 20; s++ {
		acked, survived := runNoFsyncSeed(t, s, dim)
		if acked == 0 {
			t.Fatalf("seed %d: acknowledged nothing, so the arm proves nothing", s)
		}
		if survived > acked {
			t.Fatalf("seed %d: %d records survived out of %d acknowledged, which is impossible", s, survived, acked)
		}
		if survived < acked {
			lostSomewhere++
		}
	}
	if lostSomewhere == 0 {
		t.Fatal("an engine that never fsyncs lost nothing under a power cut: the layer is not modeling the fsync boundary")
	}
	t.Logf("an engine without fsync-before-ack lost acknowledged writes in %d of 20 seeds", lostSomewhere)
}

// runPowerLossSeed drives one scenario and reports whether the crash actually
// removed unsynced bytes. It fails the test if any acknowledged write is gone.
func runPowerLossSeed(t *testing.T, seed uint64, dim int, policy FsyncPolicy) bool {
	t.Helper()

	// Pass one, on a throwaway directory: learn how many writes this sequence
	// issues, so pass two can cut the power inside it rather than after it. At
	// rest an engine that fsyncs before it acknowledges has nothing unsynced,
	// and a crash there would remove nothing and prove nothing.
	//
	// It counts under FsyncNever whatever policy is being measured. The count
	// is identical either way, because Append flushes unconditionally and only
	// the barrier after the flush depends on the policy, and skipping the
	// barrier here turns a pass that costs one fsync per record into one that
	// costs none.
	countingDisk := faultio.NewDisk()
	countDB, err := openWith(t.TempDir(), vector.CosineDistance, FsyncNever, seed, DefaultCompactionPolicy, countingDisk.Opener())
	if err != nil {
		t.Fatalf("seed %d: open for counting: %v", seed, err)
	}
	if n, _ := applyOps(t, countDB, newCrashOracle(), opsRNG(seed), dim); n == 0 {
		t.Fatalf("seed %d: the counting pass acknowledged nothing", seed)
	}
	if cerr := countDB.Close(); cerr != nil {
		t.Fatalf("seed %d: close the counting db: %v", seed, cerr)
	}
	totalWrites := countingDisk.Writes()
	if totalWrites < 2 {
		t.Fatalf("seed %d: the sequence issued %d writes, too few to cut power inside it", seed, totalWrites)
	}

	// Pass two: the same sequence on a fresh directory, with the power cut
	// landing at a chosen write. The draw starts at the second write, not the
	// first, so at least one record crosses the barrier before the machine
	// dies: a scenario that acknowledges nothing cannot lose anything either,
	// and would be a green that proves nothing.
	faultRNG := crashRNG(seed)
	cutAt := 2 + faultRNG.IntN(totalWrites-1)

	dir := t.TempDir()
	disk := faultio.NewDisk()
	disk.LoseNames()
	db, err := openWith(dir, vector.CosineDistance, policy, seed, DefaultCompactionPolicy, disk.Opener())
	if err != nil {
		t.Fatalf("seed %d: open: %v", seed, err)
	}
	if aerr := disk.ArmCrashAfter(cutAt, faultio.LoseSuffixAt(faultRNG)); aerr != nil {
		t.Fatalf("seed %d: arm the power cut: %v", seed, aerr)
	}

	oracle := newCrashOracle()
	acked, air := applyOps(t, db, oracle, opsRNG(seed), dim)
	if acked == 0 {
		t.Fatalf("seed %d: the power cut landed before the first acknowledgement", seed)
	}
	if !disk.Crashed() {
		// The sequence ran out before the armed write, which happens when the
		// startup path issues fewer writes than pass one saw. Cut the power now
		// so the scenario still ends in a crash and not a clean shutdown.
		if cerr := disk.Crash(faultio.LoseSuffixAt(faultRNG)); cerr != nil {
			t.Fatalf("seed %d: crash: %v", seed, cerr)
		}
	}

	assertOracleSurvived(t, seed, dir, oracle, air)
	return disk.BytesCut() > 0
}

// opsRNG is the draw that decides the operation sequence.
func opsRNG(seed uint64) *rand.Rand {
	return rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic RNG for a reproducible scenario, not security
}

// crashRNG is the draw that decides where the power cut lands and how much of
// the unsynced region survives it. It is a separate stream from opsRNG so the
// fault schedule is not correlated with the workload it interrupts.
func crashRNG(seed uint64) *rand.Rand {
	return rand.New(rand.NewPCG(seed, 0x9E3779B97F4A7C15)) //nolint:gosec // deterministic RNG for a reproducible scenario, not security
}

// runNoFsyncSeed drives the red arm and returns how many records were
// acknowledged and how many survived the power cut.
func runNoFsyncSeed(t *testing.T, seed uint64, dim int) (acked, survived int) {
	t.Helper()
	dir := t.TempDir()

	disk := faultio.NewDisk()
	db, err := openWith(dir, vector.CosineDistance, FsyncNever, seed, DefaultCompactionPolicy, disk.Opener())
	if err != nil {
		t.Fatalf("seed %d: open: %v", seed, err)
	}
	acked, _ = applyOps(t, db, newCrashOracle(), opsRNG(seed), dim)
	if cerr := disk.Crash(faultio.LoseAllUnsynced()); cerr != nil {
		t.Fatalf("seed %d: crash: %v", seed, cerr)
	}

	records, rerr := ReadAllRecords(dir)
	if rerr != nil {
		t.Fatalf("seed %d: read wal after crash: %v", seed, rerr)
	}
	return acked, len(records)
}

// TestDropUnsynced_ANewSegmentSurvivesPowerLoss fills several segments of the log
// and cuts the power. Every record was acknowledged, so all of them have to be
// there, including the ones in a segment that was created a moment before.
func TestDropUnsynced_ANewSegmentSurvivesPowerLoss(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk()
	disk.LoseNames()
	wal, err := openWALWith(dir, FsyncAlways, 256, disk.Opener())
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	const records = 20
	for i := uint64(1); i <= records; i++ {
		if _, err := wal.Append(OpUpsert, vector.Vector{ID: i, Data: []float32{1, 2, 3, 4}}); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	segments, err := listSegments(dir)
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	got, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if len(got) != records || len(segments) < 3 {
		t.Fatalf("%d of %d records and %d segments came back, want all of them in at least 3", len(got), records, len(segments))
	}
}

// oneBadSync is a file whose fsync fails once and then works again, although the
// bytes of the failed one never reached the disk. Linux behaves like this.
type oneBadSync struct {
	faultio.File
	bad *bool
}

func (f oneBadSync) Sync() error {
	if *f.bad {
		*f.bad = false
		return errDisk
	}
	return f.File.Sync()
}

// TestDropUnsynced_AFailedSyncEndsTheLog fails one fsync and appends again. If the
// log took that record, it would acknowledge it on top of bytes that may not be
// on the disk, and reading the log would stop before it.
func TestDropUnsynced_AFailedSyncEndsTheLog(t *testing.T) {
	bad := false
	wal, err := openWALWith(t.TempDir(), FsyncAlways, defaultSegmentBytes, func(path string, flag int, perm os.FileMode) (faultio.File, error) {
		f, err := faultio.OSOpener(path, flag, perm)
		return oneBadSync{f, &bad}, err
	})
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := wal.Append(OpUpsert, makeVec(1, 4)); err != nil {
		t.Fatalf("append: %v", err)
	}
	bad = true
	for i := uint64(2); i <= 3; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(i, 4)); !errors.Is(err, errDisk) {
			t.Fatalf("append %d gave %v, want the error of the disk", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
}

// inFlight names the operation that was in the air when the power went out: the
// one whose record may already be on disk and whose caller never got an answer.
type inFlight struct {
	deleted  uint64 // the id a delete was trying to remove
	isDelete bool
}

// applyOps runs the deterministic upsert and delete sequence against db,
// recording in the oracle exactly what was acknowledged, and stops at the first
// error, which is how a power cut mid-sequence reaches a caller. It returns how
// many operations were acknowledged and what was in flight when it stopped.
//
// An operation that returned an error has an undefined outcome: its record may
// already be in the page cache and may survive the crash. For an upsert of a
// fresh id that is harmless, since the oracle never listed it. For a delete it
// is not: the oracle still lists the id as live, and if the delete survives,
// recovery is right to have applied it. So the survival check leaves out the id
// of a delete that was in flight.
func applyOps(t *testing.T, db *DB, oracle *crashOracle, rng *rand.Rand, dim int) (int, inFlight) {
	t.Helper()
	ops := 20 + rng.IntN(60)
	acked, nextID := 0, uint64(1)
	for range ops {
		if len(oracle.live) > 0 && rng.IntN(4) == 0 {
			victim := pickLiveID(rng, oracle)
			if err := db.Delete(victim); err != nil {
				return acked, inFlight{deleted: victim, isDelete: true}
			}
			oracle.delete(victim)
		} else {
			v := vector.Vector{ID: nextID, Data: randData(rng, dim)}
			nextID++
			if err := db.Upsert(v); err != nil {
				return acked, inFlight{}
			}
			oracle.upsert(v)
		}
		acked++
	}
	return acked, inFlight{}
}

// assertOracleSurvived recovers from dir and fails if any acknowledged write is
// missing, altered, or no longer findable through the index, or if an id came
// back after its delete was acknowledged.
func assertOracleSurvived(t *testing.T, seed uint64, dir string, oracle *crashOracle, air inFlight) {
	t.Helper()
	state, err := Recover(dir, vector.CosineDistance, seed)
	if err != nil {
		t.Fatalf("seed %d: recover after power loss: %v", seed, err)
	}
	for id, want := range oracle.live {
		if air.isDelete && id == air.deleted {
			continue // its delete was never acknowledged, so either outcome is correct
		}
		got, gerr := state.Store.Get(id)
		if gerr != nil {
			t.Fatalf("seed %d: acknowledged id %d lost to the power cut: %v", seed, id, gerr)
		}
		if len(got.Data) != len(want.Data) {
			t.Fatalf("seed %d: id %d data len mismatch after the power cut", seed, id)
		}
		for j := range want.Data {
			if got.Data[j] != want.Data[j] {
				t.Fatalf("seed %d: id %d data mismatch at %d after the power cut", seed, id, j)
			}
		}
	}
	oracle.checkGone(t, seed, state)
	checked := 0
	for id, want := range oracle.live {
		if air.isDelete && id == air.deleted {
			continue
		}
		found := false
		for _, n := range state.Index.Search(want.Data, 5) {
			if n.ID == id {
				found = true
				break
			}
		}
		if !found {
			t.Fatalf("seed %d: acknowledged id %d not searchable after the power cut", seed, id)
		}
		checked++
		if checked >= 5 {
			break
		}
	}
}

// TestDropUnsynced_ANewFolderSurvivesPowerLoss opens the log in a folder that is not
// there yet, and in one that someone made just before and did not sync. If the
// name of the folder were lost with the power, every acknowledged record would be.
func TestDropUnsynced_ANewFolderSurvivesPowerLoss(t *testing.T) {
	for _, made := range []bool{false, true} {
		outer := filepath.Join(t.TempDir(), "outer")
		dir := filepath.Join(outer, "data")
		disk := faultio.NewDisk()
		if made {
			if err := os.Mkdir(outer, 0o700); err != nil {
				t.Fatalf("make %s: %v", outer, err)
			}
			disk.LoseNames(dir)
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatalf("make %s: %v", dir, err)
			}
		} else {
			disk.LoseNames(outer, dir)
		}
		wal, err := openWALWith(dir, FsyncAlways, defaultSegmentBytes, disk.Opener())
		if err != nil {
			t.Fatalf("made before %v: open: %v", made, err)
		}
		if _, err := wal.Append(OpUpsert, vector.Vector{ID: 1, Data: []float32{1, 2}}); err != nil {
			t.Fatalf("made before %v: append: %v", made, err)
		}
		if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
			t.Fatalf("made before %v: crash: %v", made, err)
		}
		if got, err := ReadAllRecords(dir); err != nil || len(got) != 1 {
			t.Fatalf("made before %v: %d records came back and not 1: %v", made, len(got), err)
		}
	}
}

// TestDropUnsynced_AStartKeepsWhatItRead kills a process at each one of its syncs
// and opens the database over what it left, which can have a record that was
// written and not synced. A client can see it from then on, so when the power
// goes after that, it has to be there.
//
// The red arm opens it with syncs that do nothing, and it has to lose something.
func TestDropUnsynced_AStartKeepsWhatItRead(t *testing.T) {
	open := func(dir string, files faultio.Opener) (*DB, error) {
		return openWith(dir, vector.CosineDistance, FsyncAlways, 1, DefaultCompactionPolicy, files)
	}
	upsert := func(id uint64) func(*DB) error {
		return func(db *DB) error { return db.Upsert(vector.Vector{ID: id, Data: []float32{1, float32(id)}}) }
	}
	work := []func(*DB) error{upsert(1), upsert(2), (*DB).Checkpoint, upsert(3), upsert(4)}
	for _, red := range []bool{false, true} {
		lost := 0
		for syncs, alive := 0, false; !alive; syncs++ {
			dir := t.TempDir()
			disk := faultio.NewDisk()
			disk.LoseNames()
			left := syncs
			killed := func() bool { left--; return left < 0 }
			db, err := open(dir, faultio.KilledAtSync(disk.Opener(), killed))
			for _, step := range work {
				if err == nil {
					err = step(db)
				}
			}
			alive = err == nil

			files := disk.Opener()
			if red {
				files = faultio.DeafBarrier(files)
			}
			if db, err = open(dir, files); err != nil {
				t.Fatalf("killed at sync %d: open: %v", syncs+1, err)
			}
			read := db.store.IDs()
			if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
				t.Fatalf("crash: %v", err)
			}
			if db, err = open(dir, faultio.OSOpener); err != nil {
				t.Fatalf("killed at sync %d: open after the cut: %v", syncs+1, err)
			}
			if after := db.store.IDs(); !reflect.DeepEqual(read, after) {
				if lost++; !red {
					t.Fatalf("killed at sync %d: the database had %v, and after the cut it has %v", syncs+1, read, after)
				}
			}
			_ = db.Close()
		}
		if red && lost == 0 {
			t.Fatal("no start read anything that a cut could take, so keeping it means nothing")
		}
	}
}
