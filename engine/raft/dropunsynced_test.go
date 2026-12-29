package raft

import (
	"bytes"
	"errors"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"naylamp/engine/faultio"
)

// These tests are about the write path that naylampd runs: a Raft node, and the
// fsync in AppendEntries that stands between a client write and its
// acknowledgement. The power is cut at the IO layer, so what survives is what
// crossed that barrier and nothing else.
//
// The red arms use a barrier that does nothing, an opener whose files accept
// Sync and ignore it, and leave the code of the node as it is. The same failure
// reaches production through a drive that ignores a cache flush, or a
// filesystem mounted without barriers.
//
// The model takes a rename as durable at once, so the fsync of the directory
// that has to follow it is not checked here. The one that follows the creation
// of a segment is.

// TestDropUnsynced_AppendedEntriesSurvivePowerLoss is the positive arm: cut the
// power in the middle of the write stream and every batch AppendEntries
// acknowledged has to come back, byte for byte, through a real reopen.
func TestDropUnsynced_AppendedEntriesSurvivePowerLoss(t *testing.T) {
	const seeds = 60
	cutSomething := 0
	for s := uint64(1); s <= seeds; s++ {
		if runStoragePowerLoss(t, s) {
			cutSomething++
		}
	}
	if cutSomething == 0 {
		t.Fatal("every seed came through with its log untouched: no fault was applied, so no survival was demonstrated")
	}
	t.Logf("power cut removed unsynced bytes in %d of %d seeds, and 0 acknowledged entries were lost", cutSomething, seeds)
}

// TestDropUnsynced_WithoutFsyncAppendedEntriesAreLost is the red arm. A node
// whose barrier does nothing must lose entries it acknowledged. If it does not,
// the test above would not notice a missing fsync either.
func TestDropUnsynced_WithoutFsyncAppendedEntriesAreLost(t *testing.T) {
	lostSomewhere := 0
	for s := uint64(1); s <= 20; s++ {
		acked, survived := runStorageNoBarrier(t, s)
		if acked == 0 {
			t.Fatalf("seed %d: no batch was ever acknowledged, so there is nothing whose loss would be a fault", s)
		}
		if survived > acked {
			t.Fatalf("seed %d: %d entries survived out of %d acknowledged, which is impossible", s, survived, acked)
		}
		if survived < acked {
			lostSomewhere++
		}
	}
	if lostSomewhere == 0 {
		t.Fatal("a node whose fsync does nothing lost no acknowledged entries: the layer is not modeling the barrier")
	}
	t.Logf("a node without a real fsync-before-ack lost acknowledged entries in %d of 20 seeds", lostSomewhere)
}

// runStoragePowerLoss drives one positive scenario and reports whether the
// crash actually removed unsynced bytes.
func runStoragePowerLoss(t *testing.T, seed uint64) bool {
	t.Helper()

	// Pass one on a throwaway directory, to learn how many writes the sequence
	// issues so pass two can cut the power inside it. A node that fsyncs before
	// it acknowledges has nothing unsynced while it sits still, so a crash at
	// rest leaves the log exactly as an orderly shutdown would.
	counting := faultio.NewDisk()
	countS, _, _, _, err := OpenStorageWith(t.TempDir(), 256, counting.Opener())
	if err != nil {
		t.Fatalf("seed %d: open for counting: %v", seed, err)
	}
	// A batch fsyncs once, at the end, however many entries it holds, so the
	// first acknowledgement can be several writes in. Cutting the power before
	// it would leave nothing acknowledged and nothing to prove.
	firstAck := 0
	appendBatches(countS, seed, func() {
		if firstAck == 0 {
			firstAck = counting.Writes()
		}
	})
	if cerr := countS.Close(); cerr != nil {
		t.Fatalf("seed %d: close counting storage: %v", seed, cerr)
	}
	totalWrites := counting.Writes()
	if firstAck == 0 || totalWrites <= firstAck {
		t.Fatalf("seed %d: %d writes with the first acknowledgement at %d, no room to cut power after it", seed, totalWrites, firstAck)
	}

	faultRNG := rand.New(rand.NewPCG(seed, 0x9E3779B97F4A7C15)) //nolint:gosec // deterministic fault schedule, not security
	cutAt := firstAck + 1 + faultRNG.IntN(totalWrites-firstAck)

	dir := t.TempDir()
	disk := faultio.NewDisk()
	disk.LoseNames() // the segments rotate, and a new one has to stay too
	s, _, _, _, err := OpenStorageWith(dir, 256, disk.Opener())
	if err != nil {
		t.Fatalf("seed %d: open: %v", seed, err)
	}
	if aerr := disk.ArmCrashAfter(cutAt, faultio.LoseSuffixAt(faultRNG)); aerr != nil {
		t.Fatalf("seed %d: arm the power cut: %v", seed, aerr)
	}

	acked := appendBatches(s, seed, nil)
	if len(acked) == 0 {
		t.Fatalf("seed %d: the power cut landed before the first acknowledgement", seed)
	}
	if !disk.Crashed() {
		if cerr := disk.Crash(faultio.LoseSuffixAt(faultRNG)); cerr != nil {
			t.Fatalf("seed %d: crash: %v", seed, cerr)
		}
	}

	// Recovery is real: a fresh OpenStorage over the same directory, with the
	// ordinary opener, replaying the segments that survived.
	back, _, _, recovered, rerr := OpenStorage(dir, 256)
	if rerr != nil {
		t.Fatalf("seed %d: reopen after power loss: %v", seed, rerr)
	}
	defer func() { _ = back.Close() }()
	byIndex := make(map[uint64]Entry, len(recovered))
	for _, e := range recovered {
		byIndex[e.Index] = e
	}
	for _, want := range acked {
		got, ok := byIndex[want.Index]
		if !ok {
			t.Fatalf("seed %d: acknowledged entry %d lost to the power cut", seed, want.Index)
		}
		if got.Term != want.Term || !bytes.Equal(got.Data, want.Data) {
			t.Fatalf("seed %d: acknowledged entry %d came back altered: term %d/%d", seed, want.Index, got.Term, want.Term)
		}
	}
	return disk.BytesCut() > 0
}

// runStorageNoBarrier drives the red arm and returns how many entries were
// acknowledged and how many survived.
func runStorageNoBarrier(t *testing.T, seed uint64) (acked, survived int) {
	t.Helper()
	dir := t.TempDir()

	disk := faultio.NewDisk()
	s, _, _, _, err := OpenStorageWith(dir, 256, faultio.DeafBarrier(disk.Opener()))
	if err != nil {
		t.Fatalf("seed %d: open: %v", seed, err)
	}
	entries := appendBatches(s, seed, nil)
	if cerr := disk.Crash(faultio.LoseAllUnsynced()); cerr != nil {
		t.Fatalf("seed %d: crash: %v", seed, cerr)
	}

	back, _, _, recovered, rerr := OpenStorage(dir, 256)
	if rerr != nil {
		t.Fatalf("seed %d: reopen after power loss: %v", seed, rerr)
	}
	defer func() { _ = back.Close() }()
	return len(entries), len(recovered)
}

// appendBatches writes a deterministic run of batches and returns the entries
// that AppendEntries acknowledged, stopping at the first error, which is how a
// power cut mid-batch reaches a caller. The entries of a batch that failed are
// not acknowledged and are not returned: their outcome is undefined and the
// claim under test says nothing about them.
//
// onAck, when given, fires after each acknowledged batch, which is how the
// counting pass learns where the first acknowledgement fell.
func appendBatches(s *Storage, seed uint64, onAck func()) []Entry {
	rng := rand.New(rand.NewPCG(seed, 0)) //nolint:gosec // deterministic sequence, not security
	var acked []Entry
	index, term := uint64(1), uint64(7)
	batches := 8 + rng.IntN(12)
	for range batches {
		n := 1 + rng.IntN(4)
		batch := make([]Entry, 0, n)
		for range n {
			batch = append(batch, Entry{
				Index: index,
				Term:  term,
				Data:  fmt.Appendf(nil, "seed-%d-entry-%d-payload", seed, index),
			})
			index++
		}
		if err := s.AppendEntries(batch); err != nil {
			return acked
		}
		acked = append(acked, batch...)
		if onAck != nil {
			onAck()
		}
	}
	return acked
}

// The hard state has tests of its own because it is a separate claim. The entry
// log carries acknowledged client writes. The hard state carries Term and Vote,
// and a node that comes back having forgotten its vote can vote twice in the
// same term and help elect two leaders.
//
// The hard state is replaced by writing a temporary file, syncing it and
// renaming it into place. The injector follows a file by its identity through
// the rename, so a missing fsync there shows.

// TestDropUnsynced_HardStateSurvivesPowerLoss is the positive arm: a hard state
// that SaveHardState acknowledged has to come back exactly.
func TestDropUnsynced_HardStateSurvivesPowerLoss(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk()
	s, _, _, _, err := OpenStorageWith(dir, 256, disk.Opener())
	if err != nil {
		t.Fatalf("open: %v", err)
	}

	want := HardState{Term: 9, Vote: 3, Commit: 4}
	if serr := s.SaveHardState(want); serr != nil {
		t.Fatalf("save hard state: %v", serr)
	}
	// Something unsynced has to be on the floor, or the crash proves nothing.
	if aerr := s.AppendEntries([]Entry{{Index: 1, Term: 9, Data: []byte("committed")}}); aerr != nil {
		t.Fatalf("append: %v", aerr)
	}
	if aerr := disk.ArmCrashAfter(1, faultio.LoseAllUnsynced()); aerr != nil {
		t.Fatalf("arm: %v", aerr)
	}
	_ = s.AppendEntries([]Entry{{Index: 2, Term: 9, Data: []byte("in flight when the lights went out")}})
	if !disk.Crashed() {
		t.Fatal("the armed power cut never fired")
	}
	if disk.BytesCut() == 0 {
		t.Fatal("the power cut removed nothing, so surviving it means nothing")
	}

	_, got, _, _, rerr := OpenStorage(dir, 256)
	if rerr != nil {
		t.Fatalf("reopen after power loss: %v", rerr)
	}
	if got != want {
		t.Fatalf("the acknowledged hard state came back as %+v, want %+v", got, want)
	}
}

// TestDropUnsynced_WithoutFsyncTheHardStateIsLost is the red arm. A node whose
// barrier does nothing must not bring its vote back intact. Coming back unusable
// counts too: refusing to start is not a node voting twice.
func TestDropUnsynced_WithoutFsyncTheHardStateIsLost(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk()
	s, _, _, _, err := OpenStorageWith(dir, 256, faultio.DeafBarrier(disk.Opener()))
	if err != nil {
		t.Fatalf("open: %v", err)
	}

	want := HardState{Term: 9, Vote: 3, Commit: 0}
	if serr := s.SaveHardState(want); serr != nil {
		t.Fatalf("save hard state: %v", serr)
	}
	if cerr := disk.Crash(faultio.LoseAllUnsynced()); cerr != nil {
		t.Fatalf("crash: %v", cerr)
	}

	_, got, _, _, rerr := OpenStorage(dir, 256)
	if rerr == nil && got == want {
		t.Fatal("a node whose fsync does nothing brought its vote back intact after a power cut")
	}
	if rerr != nil {
		t.Logf("without a real barrier the node refuses to start: %v", rerr)
	} else {
		t.Logf("without a real barrier the vote came back as %+v instead of %+v", got, want)
	}
}

// A snapshot takes the place of the entries that it covers, which are deleted
// after it, so a snapshot that did not reach the disk would lose all of them. It
// is replaced in the same way as the hard state.

// cutAtSync is a file of a disk that loses power when a sync is asked for and
// before it does anything, once *left syncs have been asked for.
type cutAtSync struct {
	faultio.File
	disk *faultio.Disk
	left *int
}

func (f cutAtSync) Sync() error {
	if *f.left--; *f.left == 0 {
		return errors.Join(errors.New("the power went out"), f.disk.Crash(faultio.LoseAllUnsynced()))
	}
	return f.File.Sync()
}

// TestDropUnsynced_ASnapshotSurvivesPowerLoss replaces a snapshot and cuts the
// power at every write of the new one, at every sync, and after the last. What
// comes back has to be one of the two, whole, and the new one once SaveSnapshot
// returned.
func TestDropUnsynced_ASnapshotSurvivesPowerLoss(t *testing.T) {
	first := Snapshot{Index: 5, Term: 1, Data: bytes.Repeat([]byte("first "), 100)}
	second := Snapshot{Index: 9, Term: 2, Data: bytes.Repeat([]byte("second "), 100)}
	same := func(a *Snapshot, b Snapshot) bool {
		return a != nil && a.Index == b.Index && a.Term == b.Term && bytes.Equal(a.Data, b.Data)
	}
	for _, where := range []string{"write", "sync"} {
		cuts := 0
		for at, last := 1, false; !last; at++ {
			dir := t.TempDir()
			disk := faultio.NewDisk()
			left := 0
			s, _, _, _, err := OpenStorageWith(dir, 256, func(path string, flag int, perm os.FileMode) (faultio.File, error) {
				f, err := disk.Opener()(path, flag, perm)
				return cutAtSync{f, disk, &left}, err
			})
			if err != nil {
				t.Fatalf("open: %v", err)
			}
			if err := s.SaveSnapshot(first); err != nil {
				t.Fatalf("save the first snapshot: %v", err)
			}
			if where == "sync" {
				left = at
			} else if err := disk.ArmCrashAfter(at, faultio.LoseAllUnsynced()); err != nil {
				t.Fatalf("arm: %v", err)
			}
			saved := s.SaveSnapshot(second) == nil
			if last = !disk.Crashed(); last {
				if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
					t.Fatalf("crash: %v", err)
				}
			}
			if disk.BytesCut() > 0 {
				cuts++
			}
			_, _, got, _, err := OpenStorage(dir, 256)
			if err != nil {
				t.Fatalf("cut at %s %d: reopen: %v", where, at, err)
			}
			if !same(got, second) && (saved || !same(got, first)) {
				t.Fatalf("cut at %s %d, saved %v: %+v came back", where, at, saved, got)
			}
			if last && !saved {
				t.Fatalf("with no cut the snapshot was not saved")
			}
		}
		if cuts == 0 {
			t.Fatalf("no cut at a %s took anything, so surviving them means nothing", where)
		}
	}
}

// TestDropUnsynced_WithoutFsyncASnapshotIsLost is the red arm: with a barrier that
// does nothing, a snapshot that was saved must not come back.
func TestDropUnsynced_WithoutFsyncASnapshotIsLost(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk()
	s, _, _, _, err := OpenStorageWith(dir, 256, faultio.DeafBarrier(disk.Opener()))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if err := s.SaveSnapshot(Snapshot{Index: 5, Term: 1, Data: []byte("state")}); err != nil {
		t.Fatalf("save: %v", err)
	}
	if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
		t.Fatalf("crash: %v", err)
	}
	if _, _, got, _, err := OpenStorage(dir, 256); err == nil {
		t.Fatalf("a storage whose fsync does nothing opened after a power cut, with %+v", got)
	}
}

// TestDropUnsynced_ANewFolderSurvivesPowerLoss opens the log in a folder that is not
// there yet, and in one that someone made just before and did not sync. If the
// name of the folder were lost with the power, every acknowledged entry would be.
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
		s, _, _, _, err := OpenStorageWith(dir, 256, disk.Opener())
		if err != nil {
			t.Fatalf("made before %v: open: %v", made, err)
		}
		acked := appendBatches(s, 1, nil)
		if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
			t.Fatalf("made before %v: crash: %v", made, err)
		}
		back, _, _, recovered, err := OpenStorage(dir, 256)
		if err != nil {
			t.Fatalf("made before %v: open again: %v", made, err)
		}
		_ = back.Close()
		if len(acked) == 0 || len(recovered) != len(acked) {
			t.Fatalf("made before %v: %d entries were acknowledged and %d came back", made, len(acked), len(recovered))
		}
	}
}

// TestDropUnsynced_AStartKeepsWhatItRead kills a process at each one of its syncs
// and starts another over what it left, which can have a vote, a snapshot or
// entries that were written and not synced. The new one answers for all that it
// read, so when the power goes after that start, all of it has to be there.
//
// The red arm is a start whose syncs do nothing, and it has to lose something.
func TestDropUnsynced_AStartKeepsWhatItRead(t *testing.T) {
	type state struct {
		hs      HardState
		snap    *Snapshot
		entries []Entry
	}
	start := func(dir string, open faultio.Opener) state {
		t.Helper()
		_, hs, snap, entries, err := OpenStorageWith(dir, 256, open)
		if err != nil {
			t.Fatalf("start: %v", err)
		}
		return state{hs, snap, entries}
	}
	long := string(bytes.Repeat([]byte("x"), 200)) // a segment for each entry
	work := []func(*Storage) error{
		func(s *Storage) error { return s.SaveHardState(HardState{Term: 1, Vote: 2}) },
		func(s *Storage) error { return s.AppendEntries([]Entry{dataEnt(1, 1, "a"), dataEnt(2, 1, "b")}) },
		func(s *Storage) error { return s.SaveHardState(HardState{Term: 2, Vote: 3, Commit: 1}) },
		func(s *Storage) error { return s.SaveSnapshot(Snapshot{Index: 1, Term: 1, Data: []byte("a")}) },
		func(s *Storage) error {
			return s.AppendEntries([]Entry{dataEnt(2, 2, long), dataEnt(3, 2, long), dataEnt(4, 2, long)})
		},
	}
	for _, red := range []bool{false, true} {
		lost := 0
		for syncs, alive := 0, false; !alive; syncs++ {
			dir := t.TempDir()
			disk := faultio.NewDisk()
			disk.LoseNames()
			left := syncs
			killed := func() bool { left--; return left < 0 }
			s, _, _, _, err := OpenStorageWith(dir, 256, faultio.KilledAtSync(disk.Opener(), killed))
			for _, step := range work {
				if err == nil {
					err = step(s)
				}
			}
			alive = err == nil

			open := disk.Opener()
			if red {
				open = faultio.DeafBarrier(open)
			}
			read := start(dir, open)
			if err := disk.Crash(faultio.LoseAllUnsynced()); err != nil {
				t.Fatalf("crash: %v", err)
			}
			if after := start(dir, faultio.OSOpener); !reflect.DeepEqual(read, after) {
				if lost++; !red {
					t.Fatalf("killed at sync %d: the start read %+v, and after the cut there is %+v", syncs+1, read, after)
				}
			}
		}
		if red && lost == 0 {
			t.Fatal("no start read anything that a cut could take, so keeping it means nothing")
		}
	}
}
