package raft

import (
	"math/rand/v2"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"naylamp/engine/cluster"
	"naylamp/engine/faultio"
)

// The tests of PersistedEntries. The accessor exists so that an audit does not
// report a lost write where nothing was lost. Its own mistake would be the
// opposite one, to report as persisted what the disk does not hold, and four of
// these tests, R1 to R4, look for that.
//
// The other two look at the opposite side. V1 asks for every entry that was
// synced, so an accessor that gave back fewer fails it. V2a asks both accessors
// about one log whose commit index is one entry short, and only this one may
// return the last entry.

// restoredRaft opens dir cold, hands what came off the disk to a fresh Raft the
// way a restart does, and returns it. Nothing here fabricates state: the entries
// are whatever OpenStorage recovered.
func restoredRaft(t *testing.T, dir string) (*Raft, []Entry, error) {
	t.Helper()
	s, hs, snap, entries, err := OpenStorage(dir, 256)
	if err != nil {
		// Damage before the final segment is ErrCorruptLog and the directory does
		// not open at all. That is a legitimate outcome of "nothing here is
		// persisted", not a failure of this bench, so it goes back to the caller.
		return nil, nil, err
	}
	defer func() { _ = s.Close() }()
	cfg := cluster.Config{Nodes: []cluster.NodeAddr{{ID: 1}, {ID: 2}, {ID: 3}}}
	r, nerr := New(1, cfg, rand.New(rand.NewPCG(1, 2)), DefaultOptions()) //nolint:gosec // deterministic, not security
	if nerr != nil {
		t.Fatalf("new raft: %v", nerr)
	}
	// A Restore failure does not mean that nothing is persisted. It means that
	// the test built a state no replica can be in, such as entries at a term
	// the hard state never reached. Returned as an open error it would pass for
	// a result, so it stops the test.
	if rerr := r.Restore(hs, snap, entries); rerr != nil {
		t.Fatalf("restore rejected the fixture, so this row measured nothing: %v", rerr)
	}
	return r, entries, nil
}

// TestPersisted_WithoutFsyncNothingIsPersisted is R1: entries written
// through a barrier that does nothing, and then a power cut, cannot
// come back as persisted.
//
// Only the log has the barrier that does nothing. The hard state keeps a real
// one: without it the cut would take that file too, the directory would not
// open, and the accessor would not be asked anything.
func TestPersisted_WithoutFsyncNothingIsPersisted(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk(faultio.SyncFsync)
	honest, deaf := disk.Opener(), faultio.DeafBarrier(disk.Opener())
	s, _, _, _, err := OpenStorageWith(dir, 256, func(path string, flag int, perm os.FileMode) (faultio.File, error) {
		if strings.HasPrefix(filepath.Base(path), hardStateFile) {
			return honest(path, flag, perm)
		}
		return deaf(path, flag, perm)
	})
	if err != nil {
		t.Fatalf("open with a deaf barrier: %v", err)
	}
	acked := appendBatches(s, 11, nil)
	if len(acked) == 0 {
		t.Fatal("the sequence acknowledged nothing, so there is nothing to lose")
	}
	// A real replica saves a hard state whose term covers its log. Without this
	// the fixture is one no node could be in, and Restore says so.
	if herr := s.SaveHardState(HardState{Term: 7, Commit: 0}); herr != nil {
		t.Fatalf("hard state: %v", herr)
	}
	if cerr := disk.Crash(faultio.LoseAllUnsynced()); cerr != nil {
		t.Fatalf("cut the power: %v", cerr)
	}

	r, recovered, oerr := restoredRaft(t, dir)
	if oerr != nil {
		t.Fatalf("the directory did not open, so the accessor was not asked: %v", oerr)
	}
	if len(recovered) != 0 {
		t.Fatalf("%d of the %d acknowledged entries survived a barrier that does nothing, so this test proves nothing", len(recovered), len(acked))
	}
	if got := r.PersistedEntries(); len(got) != 0 {
		t.Fatalf("PersistedEntries reported %d entries and the disk gave up none", len(got))
	}
}

// TestPersisted_TornTailIsNotPersisted is R2: a record cut in half by
// the power going out must not come back, whole or in part, and must not
// take the process with it.
//
// A torn tail in the final segment needs a prefix that is durable and a rest,
// in the active segment, that is not. So the barrier here is real and the cut
// is armed in the middle of the sequence, as in runStoragePowerLoss. With a
// barrier that does nothing the cut lands in an earlier segment, which is
// corruption, and the directory does not open.
func TestPersisted_TornTailIsNotPersisted(t *testing.T) {
	opened := 0
	for seed := uint64(1); seed <= 12; seed++ {
		// Pass one, on a directory thrown away, to learn where the writes fall.
		counting := faultio.NewDisk(faultio.SyncFsync)
		countS, _, _, _, cerr := OpenStorageWith(t.TempDir(), 256, counting.Opener())
		if cerr != nil {
			t.Fatalf("seed %d: open for counting: %v", seed, cerr)
		}
		// The term is persisted before the entries that carry it, which is the order
		// a real node uses: it saves the term when it votes and appends at that term
		// afterwards. It goes before the crash is armed, because after it the disk
		// may be gone. An armed crash counts the writes from there on, so the ones
		// of the hard state are left out of the counts.
		if herr := countS.SaveHardState(HardState{Term: 7, Commit: 0}); herr != nil {
			t.Fatalf("seed %d: counting hard state: %v", seed, herr)
		}
		before := counting.Writes()
		firstAck := 0
		appendBatches(countS, seed, func() {
			if firstAck == 0 {
				firstAck = counting.Writes() - before
			}
		})
		total := counting.Writes() - before
		if closeErr := countS.Close(); closeErr != nil {
			t.Fatalf("seed %d: close counting: %v", seed, closeErr)
		}
		if firstAck == 0 || total <= firstAck {
			t.Fatalf("seed %d: no room to cut after the first acknowledgement", seed)
		}

		faultRNG := rand.New(rand.NewPCG(seed, 0x9E3779B97F4A7C15)) //nolint:gosec // deterministic fault schedule, not security
		cutAt := firstAck + 1 + faultRNG.IntN(total-firstAck)

		dir := t.TempDir()
		disk := faultio.NewDisk(faultio.SyncFsync)
		s, _, _, _, oerr := OpenStorageWith(dir, 256, disk.Opener())
		if oerr != nil {
			t.Fatalf("seed %d: open: %v", seed, oerr)
		}
		if herr := s.SaveHardState(HardState{Term: 7, Commit: 0}); herr != nil {
			t.Fatalf("seed %d: hard state: %v", seed, herr)
		}
		if aerr := disk.ArmCrashAfter(cutAt, faultio.LoseSuffixAt(faultRNG)); aerr != nil {
			t.Fatalf("seed %d: arm the cut: %v", seed, aerr)
		}
		appendBatches(s, seed, nil)
		if !disk.Crashed() {
			t.Fatalf("seed %d: the sequence ended before write %d of %d, where the cut was armed", seed, cutAt, total)
		}

		r, recovered, rerr := restoredRaft(t, dir)
		if rerr != nil {
			// Damage before the final segment refuses the whole directory, and
			// then nothing here is persisted either. The seeds that do open are
			// counted, because if none did the test would prove nothing.
			continue
		}
		opened++
		got := r.PersistedEntries()
		if len(got) != len(recovered) {
			t.Fatalf("seed %d: reported %d and the disk gave up %d", seed, len(got), len(recovered))
		}
		for i, e := range got {
			if e.Index != recovered[i].Index || len(e.Data) != len(recovered[i].Data) {
				t.Fatalf("seed %d: entry %d came back altered", seed, e.Index)
			}
		}
	}
	if opened == 0 {
		t.Fatal("every seed refused to open, so the truncated-tail path was never exercised and this row measured nothing")
	}
}

// TestPersisted_FlippedChecksumIsNotPersisted is R3. The bytes are all there and
// the length prefix is intact; only the CRC disagrees. An accessor that trusted
// the prefix would hand the record back.
func TestPersisted_FlippedChecksumIsNotPersisted(t *testing.T) {
	dir := t.TempDir()
	s, _, _, _ := openForTest(t, dir)
	if err := s.AppendEntries([]Entry{dataEnt(1, 7, "first"), dataEnt(2, 7, "second")}); err != nil {
		t.Fatalf("append: %v", err)
	}
	// A term at least the log's, and no commit: entries on the platter that the
	// group has not yet told this replica are agreed. That is a state a real
	// follower sits in, and Restore refuses the unreal ones.
	if err := s.SaveHardState(HardState{Term: 7, Commit: 0}); err != nil {
		t.Fatalf("hard state: %v", err)
	}
	if err := s.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// The segment ends with the checksum of its last entry. Flip a byte there,
	// and leave the length alone.
	path := dir + "/raft-000001.log"
	raw, err := os.ReadFile(path) //nolint:gosec // a path this test just created
	if err != nil {
		t.Fatalf("read segment: %v", err)
	}
	raw[len(raw)-3] ^= 0xFF
	if werr := os.WriteFile(path, raw, 0o600); werr != nil { //nolint:gosec // a path this test just created
		t.Fatalf("write segment: %v", werr)
	}

	r, _, oerr := restoredRaft(t, dir)
	if oerr != nil {
		t.Fatalf("a flipped checksum must truncate a tail, not refuse the directory: %v", oerr)
	}
	for _, e := range r.PersistedEntries() {
		if string(e.Data) == "second" {
			t.Fatal("an entry whose checksum does not verify was reported as persisted")
		}
	}
}

// TestPersisted_AppendedAfterOpenIsNotPersisted is R4: an entry appended after
// the open must not be reported. An accessor bounded by LastIndex passes R1,
// R2, R3 and V1 and fails only here.
func TestPersisted_AppendedAfterOpenIsNotPersisted(t *testing.T) {
	dir := t.TempDir()
	s, _, _, _ := openForTest(t, dir)
	if err := s.AppendEntries([]Entry{dataEnt(1, 7, "off-the-disk")}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := s.SaveHardState(HardState{Term: 7, Commit: 0}); err != nil {
		t.Fatalf("hard state: %v", err)
	}
	if err := s.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	r, recovered, oerr := restoredRaft(t, dir)
	if oerr != nil {
		t.Fatalf("cold open: %v", oerr)
	}
	if len(recovered) != 1 {
		t.Fatalf("the cold open recovered %d entries, want 1", len(recovered))
	}
	if err := r.log.Append(dataEnt(2, 7, "appended-after-the-open")); err != nil {
		t.Fatalf("append after open: %v", err)
	}
	got := r.PersistedEntries()
	if len(got) != 1 {
		t.Fatalf("PersistedEntries reported %d entries after one was appended post-open, want 1", len(got))
	}
	if string(got[0].Data) != "off-the-disk" {
		t.Fatalf("reported %q, want the entry that came off the disk", got[0].Data)
	}
}

// TestPersisted_FsyncedEntriesArePersisted is V1: what was synced comes back,
// all of it.
func TestPersisted_FsyncedEntriesArePersisted(t *testing.T) {
	dir := t.TempDir()
	disk := faultio.NewDisk(faultio.SyncFsync)
	s, _, _, _, err := OpenStorageWith(dir, 256, disk.Opener())
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	acked := appendBatches(s, 23, nil)
	if len(acked) == 0 {
		t.Fatal("nothing was acknowledged")
	}
	if herr := s.SaveHardState(HardState{Term: 7, Commit: 0}); herr != nil {
		t.Fatalf("hard state: %v", herr)
	}
	if cerr := disk.Crash(faultio.LoseAllUnsynced()); cerr != nil {
		t.Fatalf("cut the power: %v", cerr)
	}

	r, _, oerr := restoredRaft(t, dir)
	if oerr != nil {
		t.Fatalf("a real barrier must survive the cut: %v", oerr)
	}
	got := r.PersistedEntries()
	if len(got) != len(acked) {
		t.Fatalf("a real barrier acknowledged %d entries and only %d came back persisted", len(acked), len(got))
	}
}

// TestPersisted_ReachesPastTheCommitIndex is V2a: an entry that is on disk and
// past the commit index is returned, and CommittedEntries does not return it.
func TestPersisted_ReachesPastTheCommitIndex(t *testing.T) {
	dir := t.TempDir()
	s, _, _, _ := openForTest(t, dir)
	entries := []Entry{dataEnt(1, 7, "one"), dataEnt(2, 7, "two"), dataEnt(3, 7, "three")}
	if err := s.AppendEntries(entries); err != nil {
		t.Fatalf("append: %v", err)
	}
	// The hard state stops one short, which is exactly where a follower sits in
	// the milliseconds after the leader acknowledges and before the next append
	// tells it the entry is committed.
	if err := s.SaveHardState(HardState{Term: 7, Commit: 2}); err != nil {
		t.Fatalf("hard state: %v", err)
	}
	if err := s.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	r, _, oerr := restoredRaft(t, dir)
	if oerr != nil {
		t.Fatalf("cold open: %v", oerr)
	}
	committed := r.CommittedEntries()
	persisted := r.PersistedEntries()
	if len(committed) != 2 {
		t.Fatalf("CommittedEntries returned %d, want 2", len(committed))
	}
	if len(persisted) != 3 {
		t.Fatalf("PersistedEntries returned %d, want 3: the third is on the disk and below no commit index", len(persisted))
	}
	if string(persisted[2].Data) != "three" {
		t.Fatalf("the entry past the commit index came back as %q", persisted[2].Data)
	}
}
