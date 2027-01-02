package persist

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"slices"
	"testing"
	"testing/iotest"

	"naylamp/engine/faultio"
	"naylamp/engine/vector"
)

// makeVec builds a small deterministic vector for tests.
func makeVec(id uint64, dim int) vector.Vector {
	data := make([]float32, dim)
	for i := range data {
		data[i] = float32(id) + float32(i)*0.5
	}
	return vector.Vector{ID: id, Data: data}
}

// TestWAL_AppendReopenReplay checks the core durability property: records
// written and fsynced survive closing and reopening the log, and read back
// exactly (same LSN, op, and vector data).
func TestWAL_AppendReopenReplay(t *testing.T) {
	dir := t.TempDir()

	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open wal: %v", err)
	}

	const count = 500
	const dim = 16
	for i := 1; i <= count; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(uint64(i), dim)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close wal: %v", err)
	}

	// Reopen and read everything back.
	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read records: %v", err)
	}
	if len(records) != count {
		t.Fatalf("record count: got %d want %d", len(records), count)
	}
	for i, rec := range records {
		wantID := uint64(i + 1)
		if rec.LSN != wantID {
			t.Fatalf("record %d: lsn got %d want %d", i, rec.LSN, wantID)
		}
		if rec.Op != OpUpsert {
			t.Fatalf("record %d: op got %d want OpUpsert", i, rec.Op)
		}
		if rec.Vector.ID != wantID {
			t.Fatalf("record %d: vector id got %d want %d", i, rec.Vector.ID, wantID)
		}
		want := makeVec(wantID, dim)
		for j := range want.Data {
			if rec.Vector.Data[j] != want.Data[j] {
				t.Fatalf("record %d data idx %d: got %v want %v", i, j, rec.Vector.Data[j], want.Data[j])
			}
		}
	}
}

// TestWAL_DeleteRecords checks that delete records round-trip with just their id.
func TestWAL_DeleteRecords(t *testing.T) {
	dir := t.TempDir()
	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open wal: %v", err)
	}

	// Mix upserts and deletes.
	if _, err := wal.Append(OpUpsert, makeVec(1, 8)); err != nil {
		t.Fatalf("append upsert: %v", err)
	}
	if _, err := wal.Append(OpDelete, vector.Vector{ID: 1}); err != nil {
		t.Fatalf("append delete: %v", err)
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if len(records) != 2 {
		t.Fatalf("count: got %d want 2", len(records))
	}
	if records[1].Op != OpDelete || records[1].Vector.ID != 1 {
		t.Fatalf("delete record wrong: %+v", records[1])
	}
}

// TestWAL_DetectsTornTail simulates a crash mid-append by truncating the last
// segment partway through its final record. The reader must return every
// complete record before the torn one and discard the partial tail, without a
// fatal error. This is the crash-safety guarantee of the WAL.
func TestWAL_DetectsTornTail(t *testing.T) {
	dir := t.TempDir()
	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open wal: %v", err)
	}

	const count = 10
	for i := 1; i <= count; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(uint64(i), 8)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Find the last (highest-numbered) segment and tear its tail.
	nums, err := listSegments(dir)
	if err != nil {
		t.Fatalf("list segments: %v", err)
	}
	if len(nums) == 0 {
		t.Fatalf("expected at least one segment")
	}
	lastSeg := segmentPath(dir, nums[len(nums)-1])
	info, err := os.Stat(lastSeg)
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if err := os.Truncate(lastSeg, info.Size()-5); err != nil {
		t.Fatalf("truncate: %v", err)
	}

	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read after truncate: %v", err)
	}
	// The last record is torn, so we expect count-1 clean records.
	if len(records) != count-1 {
		t.Fatalf("torn tail: got %d records, want %d", len(records), count-1)
	}
	for i, rec := range records {
		if rec.LSN != uint64(i+1) {
			t.Fatalf("record %d: lsn got %d want %d", i, rec.LSN, i+1)
		}
	}
}

// TestWAL_SyncsTheCutOfATornTail opens a log that ends in a torn record, and
// looks at how long the log is when it is synced. The last time has to be after
// the cut and before anything is appended.
func TestWAL_SyncsTheCutOfATornTail(t *testing.T) {
	dir := t.TempDir()
	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := wal.Append(OpUpsert, makeVec(1, 4)); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	path := segmentPath(dir, 1)
	whole := fileSize(t, path)
	if err := appendBytes(path, []byte("a torn record")); err != nil {
		t.Fatalf("append the torn record: %v", err)
	}
	synced := int64(-1)
	watched := faultio.KilledAtSync(faultio.OSOpener, func() bool {
		synced = fileSize(t, path)
		return false
	})
	wal, err = openWALWith(dir, FsyncAlways, defaultSegmentBytes, func(name string, flag int, perm os.FileMode) (faultio.File, error) {
		if name == path {
			return watched(name, flag, perm)
		}
		return faultio.OSOpener(name, flag, perm)
	})
	if err != nil {
		t.Fatalf("open the log with a torn record: %v", err)
	}
	defer func() { _ = wal.Close() }()
	if synced != whole {
		t.Fatalf("at the last sync the log had %d bytes, want %d", synced, whole)
	}
}

// TestWAL_MonotonicLSN checks that LSNs are assigned strictly increasing with
// no gaps, both within a session and across a reopen.
func TestWAL_MonotonicLSN(t *testing.T) {
	dir := t.TempDir()

	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	for i := 1; i <= 5; i++ {
		lsn, err := wal.Append(OpUpsert, makeVec(uint64(i), 4))
		if err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
		if lsn != uint64(i) {
			t.Fatalf("lsn: got %d want %d", lsn, i)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen: the next LSN must continue from 6, not restart at 1.
	wal2, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer func() { _ = wal2.Close() }()

	lsn, err := wal2.Append(OpUpsert, makeVec(6, 4))
	if err != nil {
		t.Fatalf("append after reopen: %v", err)
	}
	if lsn != 6 {
		t.Fatalf("lsn after reopen: got %d want 6", lsn)
	}
}

// TestWAL_EmptyDir checks that reading a directory with no log yields zero
// records and no error (a fresh database).
func TestWAL_EmptyDir(t *testing.T) {
	dir := t.TempDir()
	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read empty dir: %v", err)
	}
	if len(records) != 0 {
		t.Fatalf("expected 0 records, got %d", len(records))
	}
}

// TestWAL_SegmentRotation forces a tiny segment size so many records span
// multiple segments, and checks that more than one segment file is created and
// that every record still reads back in order. This exercises rotation.
func TestWAL_SegmentRotation(t *testing.T) {
	dir := t.TempDir()

	// Tiny segment size (256 bytes) so rotation happens frequently.
	wal, err := openWAL(dir, FsyncAlways, 256)
	if err != nil {
		t.Fatalf("open wal: %v", err)
	}

	const count = 200
	const dim = 8
	for i := 1; i <= count; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(uint64(i), dim)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Expect several segments to have been created.
	nums, err := listSegments(dir)
	if err != nil {
		t.Fatalf("list segments: %v", err)
	}
	if len(nums) < 2 {
		t.Fatalf("expected rotation into multiple segments, got %d", len(nums))
	}

	// Every record must still be readable in order across segments.
	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if len(records) != count {
		t.Fatalf("record count across segments: got %d want %d", len(records), count)
	}
	for i, rec := range records {
		if rec.LSN != uint64(i+1) {
			t.Fatalf("record %d: lsn got %d want %d", i, rec.LSN, i+1)
		}
	}
}

// TestWAL_RotationSurvivesReopen checks that after rotation, reopening the WAL
// continues the LSN sequence correctly and can append into a further segment.
func TestWAL_RotationSurvivesReopen(t *testing.T) {
	dir := t.TempDir()

	wal, err := openWAL(dir, FsyncAlways, 256)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	const first = 100
	for i := 1; i <= first; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(uint64(i), 8)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen with the same small segment size and append more.
	wal2, err := openWAL(dir, FsyncAlways, 256)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	lsn, err := wal2.Append(OpUpsert, makeVec(uint64(first+1), 8))
	if err != nil {
		t.Fatalf("append after reopen: %v", err)
	}
	if lsn != uint64(first+1) {
		t.Fatalf("lsn after reopen: got %d want %d", lsn, first+1)
	}
	if err := wal2.Close(); err != nil {
		t.Fatalf("close 2: %v", err)
	}

	records, err := ReadAllRecords(dir)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if len(records) != first+1 {
		t.Fatalf("record count: got %d want %d", len(records), first+1)
	}
}

// TestScanRecords_AFailedReadIsNotATornTail reads the same bytes twice: whole
// records and a part of another one. When the file ends there, the scan ends at
// the last whole record, and its caller truncates what follows. When the disk
// fails there, the scan has to say so, because the rest may be good records.
func TestScanRecords_AFailedReadIsNotATornTail(t *testing.T) {
	var segment bytes.Buffer
	for lsn := uint64(1); lsn <= 3; lsn++ {
		rec := WALRecord{LSN: lsn, Op: OpUpsert, Vector: makeVec(lsn, 4)}
		if _, err := writeBlock(&segment, BlockWALRecord, encodeWALRecord(rec)); err != nil {
			t.Fatalf("write record %d: %v", lsn, err)
		}
	}
	two := segment.Len() / 3 * 2
	for name, cut := range map[string]int{"between records": two, "inside a record": two + headerSize + 5} {
		lsn, end, err := scanRecords(bytes.NewReader(segment.Bytes()[:cut]))
		if err != nil || lsn != 2 || end != int64(two) {
			t.Errorf("%s, the file ends: got lsn %d, end %d, err %v, want 2, %d and no error", name, lsn, end, err, two)
		}
		failing := io.MultiReader(bytes.NewReader(segment.Bytes()[:cut]), iotest.ErrReader(errDisk))
		if _, _, err := scanRecords(failing); !errors.Is(err, errDisk) {
			t.Errorf("%s, the read fails: got err %v, want the error of the read", name, err)
		}
	}
}

var errDisk = errors.New("input/output error")

// TestWAL_DamageBeforeTheLastSegment changes a byte of the first of several
// segments. That segment was synced whole before the next one was created, so no
// crash leaves it like that, and the records after the damage were acknowledged.
// Neither reading the log nor opening it may go on without them.
func TestWAL_DamageBeforeTheLastSegment(t *testing.T) {
	dir := t.TempDir()
	wal, err := openWAL(dir, FsyncAlways, 256)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	for i := uint64(1); i <= 20; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(i, 4)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	if wal.activeNum < 3 {
		t.Fatalf("the log has %d segments, want at least 3", wal.activeNum)
	}
	first := segmentPath(dir, 1)
	raw, err := os.ReadFile(first) //nolint:gosec // test-controlled path
	if err != nil {
		t.Fatalf("read the segment: %v", err)
	}
	raw[len(raw)/2] ^= 0xFF
	if err := os.WriteFile(first, raw, 0o600); err != nil { //nolint:gosec // test-controlled path
		t.Fatalf("write the segment: %v", err)
	}
	if _, err := ReadAllRecords(dir); !errors.Is(err, ErrCorruptWAL) {
		t.Errorf("reading it gave %v, want ErrCorruptWAL", err)
	}
	if _, err := OpenWAL(dir, FsyncAlways); !errors.Is(err, ErrCorruptWAL) {
		t.Errorf("opening it gave %v, want ErrCorruptWAL", err)
	}
}

// TestWAL_AnotherVersionIsNotATornTail puts one more block at the end of a log. A
// block of a later version was written whole by code that knows it, so the log
// must not be cut there. A header with version 0 was never written whole, and the
// log ends before it.
func TestWAL_AnotherVersionIsNotATornTail(t *testing.T) {
	var block bytes.Buffer
	if _, err := writeBlock(&block, BlockWALRecord, []byte("a record of another version")); err != nil {
		t.Fatalf("write the block: %v", err)
	}
	for version, want := range map[uint16]error{formatVersion + 1: ErrUnknownVersion, 0: nil} {
		dir := t.TempDir()
		wal, err := OpenWAL(dir, FsyncAlways)
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		if _, err := wal.Append(OpUpsert, makeVec(1, 4)); err != nil {
			t.Fatalf("append: %v", err)
		}
		if err := wal.Close(); err != nil {
			t.Fatalf("close: %v", err)
		}
		path := segmentPath(dir, 1)
		whole := fileSize(t, path)
		raw := bytes.Clone(block.Bytes())
		binary.LittleEndian.PutUint16(raw[4:], version)
		if err := appendBytes(path, raw); err != nil {
			t.Fatalf("append the block: %v", err)
		}
		if records, err := ReadAllRecords(dir); len(records) != 1 || !errors.Is(err, want) {
			t.Errorf("version %d: read %d records and %v, want 1 and %v", version, len(records), err, want)
		}
		if version != 0 {
			whole += int64(len(raw)) // nothing may be cut
		}
		wal, err = OpenWAL(dir, FsyncAlways)
		if !errors.Is(err, want) {
			t.Errorf("version %d: opening it gave %v, want %v", version, err, want)
		}
		if err == nil {
			_ = wal.Close()
		}
		if got := fileSize(t, path); got != whole {
			t.Errorf("version %d: the segment has %d bytes, want %d", version, got, whole)
		}
	}
}

// TestWAL_APartThatNeverReachedTheDisk puts zeros in a part of the second of
// three records, up to the end of that record or of the log. A loss of power
// leaves that when the disk had written some of its sectors and not the others.
// Wherever the part begins, the log ends at the first record that is not whole,
// and goes on from there.
func TestWAL_APartThatNeverReachedTheDisk(t *testing.T) {
	disk := faultio.NewDisk()
	disk.SkipRealSync()
	open := func(dir string) *WAL {
		wal, err := openWALWith(dir, FsyncAlways, defaultSegmentBytes, disk.Opener())
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		return wal
	}
	dir := t.TempDir()
	wal := open(dir)
	const records = 3
	for id := uint64(1); id <= records; id++ {
		if _, err := wal.Append(OpUpsert, makeVec(id, 4)); err != nil {
			t.Fatalf("append %d: %v", id, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	path := segmentPath(dir, 1)
	raw, err := os.ReadFile(path) //nolint:gosec // test-controlled path
	if err != nil {
		t.Fatalf("read the segment: %v", err)
	}
	size := len(raw) / records
	for from := size; from < 2*size; from++ {
		for _, to := range []int{2 * size, len(raw)} {
			damaged := bytes.Clone(raw)
			clear(damaged[from:to])
			whole := 0
			for whole < records && bytes.Equal(damaged[whole*size:(whole+1)*size], raw[whole*size:(whole+1)*size]) {
				whole++
			}
			if err := os.WriteFile(path, damaged, 0o600); err != nil { //nolint:gosec // test-controlled path
				t.Fatalf("write the segment: %v", err)
			}
			if got, err := ReadAllRecords(dir); len(got) != whole || err != nil {
				t.Fatalf("without the bytes from %d to %d: %d records and %v, want %d", from, to, len(got), err, whole)
			}
			wal := open(dir)
			if lsn, err := wal.Append(OpDelete, vector.Vector{ID: 9}); err != nil || lsn != uint64(whole+1) {
				t.Fatalf("without the bytes from %d to %d: the next record has lsn %d and %v, want %d", from, to, lsn, err, whole+1)
			}
			if err := wal.Close(); err != nil {
				t.Fatalf("close: %v", err)
			}
			if got, err := ReadAllRecords(dir); len(got) != whole+1 || err != nil {
				t.Fatalf("without the bytes from %d to %d: %d records after one more and %v, want %d", from, to, len(got), err, whole+1)
			}
		}
	}
}

// TestWAL_RefusesWhatItCouldNotRead appends the widest vector that can be read
// back and one that is wider by one. The second is refused before it is written,
// so the log goes on after it.
func TestWAL_RefusesWhatItCouldNotRead(t *testing.T) {
	dir := t.TempDir()
	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := wal.Append(OpUpsert, makeVec(1, MaxDims)); err != nil {
		t.Fatalf("the widest vector: %v", err)
	}
	if _, err := wal.Append(OpUpsert, makeVec(2, MaxDims+1)); !errors.Is(err, ErrTooManyDims) {
		t.Fatalf("one component more: got %v, want ErrTooManyDims", err)
	}
	if _, err := wal.Append(OpUpsert, makeVec(3, 4)); err != nil {
		t.Fatalf("the vector after it: %v", err)
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	records, err := ReadAllRecords(dir)
	if err != nil || len(records) != 2 || records[0].Vector.ID != 1 || records[1].Vector.ID != 3 {
		t.Fatalf("read %d records and %v, want those of vectors 1 and 3", len(records), err)
	}
}

// TestWAL_AnyBitOfTheLastRecord flips each bit of the last record of a log, as a
// failing disk can do. The log may end before that record or refuse to be read,
// but it never gives back a record that is not the one that was written.
func TestWAL_AnyBitOfTheLastRecord(t *testing.T) {
	dir := t.TempDir()
	wal, err := OpenWAL(dir, FsyncAlways)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	const records = 3
	for i := uint64(1); i <= records; i++ {
		if _, err := wal.Append(OpUpsert, makeVec(i, 4)); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	path := segmentPath(dir, 1)
	raw, err := os.ReadFile(path) //nolint:gosec // test-controlled path
	if err != nil {
		t.Fatalf("read the segment: %v", err)
	}
	ended, refused := 0, 0
	for bit := len(raw) / records * (records - 1) * 8; bit < len(raw)*8; bit++ {
		damaged := bytes.Clone(raw)
		damaged[bit/8] ^= 1 << (bit % 8)
		if err := os.WriteFile(path, damaged, 0o600); err != nil { //nolint:gosec // test-controlled path
			t.Fatalf("write the segment: %v", err)
		}
		got, err := ReadAllRecords(dir)
		if len(got) != records-1 {
			t.Fatalf("bit %d: %d records and %v, want %d", bit, len(got), err, records-1)
		}
		for i, rec := range got {
			if want := makeVec(uint64(i+1), 4); rec.Vector.ID != want.ID || !slices.Equal(rec.Vector.Data, want.Data) {
				t.Fatalf("bit %d: record %d came back as %+v", bit, i+1, rec)
			}
		}
		if err == nil {
			ended++
		} else {
			refused++
		}
	}
	if ended == 0 || refused == 0 {
		t.Fatalf("the log ended %d times and was refused %d times, want both", ended, refused)
	}
}
