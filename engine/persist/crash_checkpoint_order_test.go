package persist

import (
	"testing"

	"naylamp/engine/faultio"
	"naylamp/engine/hnsw"
	"naylamp/engine/vector"
)

// This file checks the order of the three steps inside checkpointWith: write
// the snapshot, point the manifest at its watermark, and reclaim the WAL
// segments the snapshot covers. A crash can leave a manifest that was published
// before its snapshot without it. The records that it covers may be gone from
// the WAL by then, so Recover refuses to open such a database.
//
// The other tests of the package do not reach that. The ones that inject faults
// never get to a checkpoint, and the ones that do use the real operating-system
// opener, where no cut can land inside one.
//
// What this file does not check:
//
//   - A missing fsync of the directory. The model takes renames and removes as
//     durable at once, as in the rest of this package.
//   - That a search finds the records. This file compares every acknowledged id
//     and vector with what was written. The TestDropUnsynced tests search.
//
// It depends on Recover reading the watermark of the manifest. If
// Recover ignored it, the wrong order would lose nothing and this
// test would stay green.

// TestCrashInsideCheckpoint_AckedWritesSurvive cuts the power at every write
// the layer intercepts inside a checkpoint and requires every acknowledged
// write to come back. The assertion is on the store that Recover gives back,
// and not on what the checkpoint returned.
//
// The sweep runs twice. With a single live segment nothing is reclaimed, as in
// the first checkpoint of a small database. With many segments the checkpoint
// deletes all but the last, and the snapshot is the only place left for what they
// held.
func TestCrashInsideCheckpoint_AckedWritesSurvive(t *testing.T) {
	for _, segmentBytes := range []int64{defaultSegmentBytes, 256} {
		sweepCheckpointCuts(t, segmentBytes)
	}
}

func sweepCheckpointCuts(t *testing.T, segmentBytes int64) {
	t.Helper()
	const acked = 150

	// Pass one, with nothing armed: learn how many writes the checkpoint issues,
	// so the sweep below can be checked against that number instead of against a
	// floor. A floor would let a tree that shrank the checkpoint to two writes
	// pass while reporting success, and the count is not a constant: it follows
	// the snapshot's size through the buffered writer, so it moves with acked
	// and with the vector width.
	writes := countCheckpointWrites(t, segmentBytes, acked)
	if writes < 2 {
		t.Fatalf("the checkpoint issued %d writes the layer can see: there is no window to sweep and this arm proves nothing", writes)
	}

	positions, tookBytes := 0, 0
	for k := 1; k <= writes; k++ {
		fired, cut, recovered := runCheckpointCutSeed(t, k, segmentBytes, acked)
		if fired {
			positions++
		}
		if cut > 0 {
			tookBytes++
		}
		if recovered != acked {
			t.Fatalf("cut point %d: %d of the %d acknowledged writes came back intact after recovery; the checkpoint destroyed durable state it had already published",
				k, recovered, acked)
		}
	}

	// Every position must have armed a crash. Positions past the end of the
	// writes would arm nothing and pass for nothing.
	if positions != writes {
		t.Fatalf("the crash fired at only %d of the %d writes the checkpoint issues: the axis does not match the stream it walks", positions, writes)
	}
	// The cut also has to remove bytes at every position. A policy that cuts at
	// the end of the file fires and takes nothing, and the assertion above
	// would then hold by itself.
	if tookBytes != writes {
		t.Fatalf("the cut removed bytes at only %d of the %d positions swept: the injector fired without taking anything and the green is empty", tookBytes, writes)
	}
	t.Logf("segments of %d bytes: power cut inside the checkpoint at every one of its %d writes, bytes removed at all of them, and all %d acknowledged writes came back intact each time", segmentBytes, writes, acked)
}

// runCheckpointCutSeed lays down a WAL with that many acknowledged records,
// arms the crash for the k-th write the layer sees after that, runs a real
// checkpoint, and reports whether the crash fired, how many bytes it removed,
// and how many records recovery brought back.
//
// The WAL is closed before the checkpoint so the sweep counts only the writes
// the checkpoint itself issues. Counted from the whole run, most positions
// would be past the end and would cut nothing.
func runCheckpointCutSeed(t *testing.T, k int, segmentBytes int64, acked int) (fired bool, cut int64, recovered int) {
	t.Helper()

	dir := t.TempDir()
	disk := faultio.NewDisk(faultio.SyncFsync)
	open := disk.Opener()

	lastLSN, snap := seedWALForCheckpoint(t, dir, segmentBytes, acked, open)

	if err := disk.ArmCrashAfter(k, faultio.LoseAllUnsynced()); err != nil {
		t.Fatalf("arming the crash for write %d: %v", k, err)
	}
	// The error is deliberately not asserted on. A checkpoint interrupted by a
	// power cut is entitled to fail; what it is not entitled to do is leave the
	// durable state unreadable. The claim is checked below, through Recover.
	_ = checkpointWith(dir, snap, lastLSN, open)

	if !disk.Crashed() {
		return false, 0, 0
	}
	rec, err := Recover(dir, vector.CosineDistance, 1)
	if err != nil {
		t.Fatalf("cut point %d: recovery refused to open a directory the engine wrote: %v", k, err)
	}
	return true, disk.BytesCut(), countIntactRecords(t, rec.Store, acked)
}

// countCheckpointWrites runs one checkpoint with nothing armed and reports how
// many writes the injecting layer saw, which is the axis the sweep walks.
func countCheckpointWrites(t *testing.T, segmentBytes int64, acked int) int {
	t.Helper()

	dir := t.TempDir()
	disk := faultio.NewDisk(faultio.SyncFsync)
	open := disk.Opener()

	lastLSN, snap := seedWALForCheckpoint(t, dir, segmentBytes, acked, open)
	before := disk.Writes()
	if err := checkpointWith(dir, snap, lastLSN, open); err != nil {
		t.Fatalf("the checkpoint failed on a tree with no crash armed: %v", err)
	}
	return disk.Writes() - before
}

// countIntactRecords reports how many of the acknowledged records came back
// with the ID and the payload they were written with. Counting the store
// instead would pass a recovery that returned the right number of wrong
// vectors, which is a defect this arm is meant to see rather than one it is
// allowed to skip.
func countIntactRecords(t *testing.T, store *vector.Store, acked int) int {
	t.Helper()

	intact := 0
	for i := 0; i < acked; i++ {
		want := vector.Vector{ID: uint64(i + 1), Data: []float32{float32(i), 1, 2, 3}}
		got, err := store.Get(want.ID)
		if err != nil {
			continue
		}
		if len(got.Data) != len(want.Data) {
			continue
		}
		same := true
		for j := range want.Data {
			if got.Data[j] != want.Data[j] {
				same = false
				break
			}
		}
		if same {
			intact++
		}
	}
	return intact
}

// seedWALForCheckpoint writes acked records through the real WAL under the
// given opener, fsyncing before each acknowledgement, and returns the last LSN
// and an index snapshot covering all of them.
func seedWALForCheckpoint(t *testing.T, dir string, segmentBytes int64, acked int, open faultio.Opener) (uint64, hnsw.IndexSnapshot) {
	t.Helper()

	wal, err := openWALWith(dir, FsyncAlways, segmentBytes, open)
	if err != nil {
		t.Fatalf("opening the wal: %v", err)
	}
	idx, store := buildTestIndex(t, 0, 4)

	var lastLSN uint64
	for i := 0; i < acked; i++ {
		v := vector.Vector{ID: uint64(i + 1), Data: []float32{float32(i), 1, 2, 3}}
		lsn, aerr := wal.Append(OpUpsert, v)
		if aerr != nil {
			t.Fatalf("appending record %d: %v", i, aerr)
		}
		lastLSN = lsn
		if serr := store.Insert(v); serr != nil {
			t.Fatalf("seeding the store with record %d: %v", i, serr)
		}
		if ierr := idx.Insert(v.ID); ierr != nil {
			t.Fatalf("seeding the index with record %d: %v", i, ierr)
		}
	}
	if cerr := wal.Close(); cerr != nil {
		t.Fatalf("closing the wal: %v", cerr)
	}
	return lastLSN, idx.Export()
}
