package persist

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"

	"naylamp/engine/faultio"
	"naylamp/engine/vector"
)

// FsyncPolicy controls how aggressively the WAL forces data to physical disk.
type FsyncPolicy uint8

const (
	// FsyncAlways calls fsync after every append: a returned Append means the
	// record is durably on disk. Safest, and the default.
	FsyncAlways FsyncPolicy = iota
	// FsyncNever never fsyncs: fast, but a crash can lose recent appends. For
	// tests and benchmarks only, never for real durability.
	FsyncNever
)

// WAL is an append-only, segmented write-ahead log. Mutations are appended to
// the active segment and forced to disk (per policy) before being applied to
// the engine, so acknowledged writes survive a crash. When the active segment
// reaches the size threshold it is rotated: closed, and a new higher-numbered
// segment is started. Splitting the log into segments lets a checkpoint reclaim
// space by deleting whole segments a snapshot already covers. Appends are
// serialized by a mutex to keep LSNs strictly ordered.
type WAL struct {
	mu           sync.Mutex
	dir          string
	policy       FsyncPolicy
	segmentBytes int64
	// open is where segment files come from.
	open faultio.Opener

	f          faultio.File
	w          *bufio.Writer
	activeNum  uint64
	activeSize int64
	lsn        uint64

	// failed is the first error that an append met, and after it the log takes
	// no more records. What the segment holds then is not known. In
	// particular, a system can report a failed fsync once, forget the bytes
	// that it could not write, and let the next fsync succeed.
	failed error
}

// OpenWAL opens (or creates) a segmented WAL in dir using the default segment
// size. Existing segments are discovered; the highest-numbered one becomes the
// active segment, a torn tail (from a crash mid-append) is truncated away, and
// the LSN sequence continues from the highest LSN found, or from the one of the
// last checkpoint when that is higher.
func OpenWAL(dir string, policy FsyncPolicy) (*WAL, error) {
	return openWAL(dir, policy, defaultSegmentBytes)
}

// openWAL is the constructor with a configurable segment size, used by tests to
// force rotation at small sizes.
func openWAL(dir string, policy FsyncPolicy, segmentBytes int64) (*WAL, error) {
	if err := syncLeft(dir, policy, faultio.OSOpener); err != nil {
		return nil, err
	}
	return openWALWith(dir, policy, segmentBytes, faultio.OSOpener)
}

// syncLeft puts on the disk what the last process left. It can have ended between
// a write or a rename and the sync after it, and what it wrote is read like the
// rest. So this goes before anything is read: a client that sees a record, or a
// snapshot that has it, can count on it.
func syncLeft(dir string, policy FsyncPolicy, open faultio.Opener) error {
	nums, err := listSegments(dir)
	if err != nil || len(nums) == 0 || policy == FsyncNever {
		return err
	}
	f, err := open(segmentPath(dir, nums[len(nums)-1]), os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return fmt.Errorf("persist: open what was there: %w", err)
	}
	if err := errors.Join(f.Sync(), f.Close(), fsyncDir(open, dir)); err != nil {
		return fmt.Errorf("persist: sync what was there: %w", err)
	}
	return nil
}

// openWALWith is the full constructor. The opener is the seam a durability test
// reaches through; every other caller wants openWAL.
func openWALWith(dir string, policy FsyncPolicy, segmentBytes int64, open faultio.Opener) (*WAL, error) {
	if err := faultio.MakeDir(open, dir, 0o750); err != nil {
		return nil, fmt.Errorf("persist: create wal dir: %w", err)
	}

	nums, err := listSegments(dir)
	if err != nil {
		return nil, err
	}

	wal := &WAL{
		dir:          dir,
		policy:       policy,
		segmentBytes: segmentBytes,
		open:         open,
	}

	if len(nums) == 0 {
		// Fresh log: start at segment 1.
		if err := wal.openActiveSegment(1, 0); err != nil {
			return nil, err
		}
		return wal, nil
	}

	// Scan every segment for the global max LSN, and the valid end offset of the
	// highest (active) segment so a torn tail can be truncated.
	activeN := nums[len(nums)-1]
	var maxLSN uint64
	var activeValidEnd int64
	for _, num := range nums {
		lastLSN, validEnd, serr := scanSegment(segmentPath(dir, num))
		if serr != nil {
			return nil, serr
		}
		if lastLSN > maxLSN {
			maxLSN = lastLSN
		}
		if num == activeN {
			activeValidEnd = validEnd
			continue
		}
		info, serr := os.Stat(segmentPath(dir, num))
		if serr != nil {
			return nil, fmt.Errorf("persist: stat segment: %w", serr)
		}
		if info.Size() > validEnd {
			return nil, fmt.Errorf("%w: segment %d is damaged at offset %d and it is not the last", ErrCorruptWAL, num, validEnd)
		}
	}

	// Truncate a torn tail on the active segment so appends continue cleanly.
	path := segmentPath(dir, activeN)
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("persist: stat active segment: %w", err)
	}
	if info.Size() > activeValidEnd {
		if err := os.Truncate(path, activeValidEnd); err != nil {
			return nil, fmt.Errorf("persist: truncate torn tail: %w", err)
		}
		// Before anything is appended. Until the first new record is synced, a loss
		// of power could otherwise bring the old end back behind it.
		if err := syncLeft(dir, policy, open); err != nil {
			return nil, err
		}
	}

	// A checkpoint deletes every segment but the active one, and that one can be
	// empty or lack its last records. A record numbered at or below the
	// checkpoint would be taken for one that the snapshot holds.
	manifest, _, err := ReadManifest(dir)
	if err != nil {
		return nil, err
	}
	wal.lsn = max(maxLSN, manifest.SnapshotLSN)
	if err := wal.openActiveSegment(activeN, activeValidEnd); err != nil {
		return nil, err
	}
	return wal, nil
}

// openActiveSegment opens the given segment number for appending and sets it as
// the active segment starting at the given size. The segment can be new, so its
// folder is synced before anything is appended: otherwise a power cut could
// take the name of the file, and with it records that were acknowledged.
func (wal *WAL) openActiveSegment(num uint64, size int64) error {
	f, err := wal.open(segmentPath(wal.dir, num), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return fmt.Errorf("persist: open wal segment: %w", err)
	}
	if err := fsyncDir(wal.open, wal.dir); err != nil {
		_ = f.Close()
		return err
	}
	wal.f = f
	wal.w = bufio.NewWriter(f)
	wal.activeNum = num
	wal.activeSize = size
	return nil
}

// Append writes a mutation to the log and returns its LSN. If the active
// segment has reached the size threshold, it is rotated first. The record is
// framed with a CRC, flushed, and (per policy) fsynced before returning, so an
// acknowledged write is durable. The mutex serializes appends so LSNs stay
// strictly ordered. After an error the log refuses every other record until it
// is opened again.
func (wal *WAL) Append(op OpType, v vector.Vector) (uint64, error) {
	if len(v.Data) > MaxDims {
		return 0, fmt.Errorf("%w: %d", ErrTooManyDims, len(v.Data))
	}
	wal.mu.Lock()
	defer wal.mu.Unlock()
	if wal.failed != nil {
		return 0, fmt.Errorf("persist: the log takes no records after an error: %w", wal.failed)
	}
	lsn, err := wal.append(op, v)
	if err != nil {
		wal.failed = err
		return 0, err
	}
	return lsn, nil
}

// append is Append with the lock held.
func (wal *WAL) append(op OpType, v vector.Vector) (uint64, error) {
	// Rotate if the active segment is full.
	if wal.activeSize >= wal.segmentBytes {
		if err := wal.rotate(); err != nil {
			return 0, err
		}
	}

	wal.lsn++
	rec := WALRecord{LSN: wal.lsn, Op: op, Vector: v}
	payload := encodeWALRecord(rec)

	n, err := writeBlock(wal.w, BlockWALRecord, payload)
	if err != nil {
		return 0, fmt.Errorf("persist: write wal record: %w", err)
	}
	if err := wal.w.Flush(); err != nil {
		return 0, fmt.Errorf("persist: flush wal: %w", err)
	}
	// Every policy but FsyncNever forces the record to the medium before the
	// append returns.
	if wal.policy != FsyncNever {
		if err := wal.f.Sync(); err != nil {
			return 0, fmt.Errorf("persist: fsync wal: %w", err)
		}
	}
	wal.activeSize += int64(n)

	return wal.lsn, nil
}

// rotate closes the active segment and opens the next-numbered one as the new
// active segment. Called when the active segment reaches the size threshold.
func (wal *WAL) rotate() error {
	if err := wal.w.Flush(); err != nil {
		return fmt.Errorf("persist: flush before rotate: %w", err)
	}
	if err := wal.f.Sync(); err != nil {
		return fmt.Errorf("persist: fsync before rotate: %w", err)
	}
	if err := wal.f.Close(); err != nil {
		return fmt.Errorf("persist: close before rotate: %w", err)
	}
	return wal.openActiveSegment(wal.activeNum+1, 0)
}

// LastLSN returns the most recently assigned LSN (0 if nothing appended yet).
func (wal *WAL) LastLSN() uint64 {
	wal.mu.Lock()
	defer wal.mu.Unlock()
	return wal.lsn
}

// Close flushes and closes the active segment. After Close the WAL must not be
// used again.
func (wal *WAL) Close() error {
	wal.mu.Lock()
	defer wal.mu.Unlock()
	if err := wal.w.Flush(); err != nil {
		return fmt.Errorf("persist: flush wal on close: %w", err)
	}
	if err := wal.f.Sync(); err != nil {
		return fmt.Errorf("persist: fsync wal on close: %w", err)
	}
	return wal.f.Close()
}

// scanSegment reads a WAL segment and returns the highest LSN it contains and
// the byte offset just past the last valid record. A missing file returns zero.
func scanSegment(path string) (lastLSN uint64, validEnd int64, err error) {
	f, oerr := os.Open(path) //nolint:gosec // path is built from a caller-provided data dir, not untrusted input
	if oerr != nil {
		if os.IsNotExist(oerr) {
			return 0, 0, nil
		}
		return 0, 0, fmt.Errorf("persist: open segment for scan: %w", oerr)
	}
	defer func() { _ = f.Close() }()
	return scanRecords(bufio.NewReader(f))
}

// scanRecords is scanSegment over an open segment. A torn or corrupt tail (from
// a crash mid-append) ends the scan; validEnd marks where clean data stops, so
// callers can truncate the torn bytes. A read that fails is an error and not an
// end: the records after it were not seen, and truncating there would lose them.
func scanRecords(r io.Reader) (lastLSN uint64, validEnd int64, err error) {
	for {
		typ, payload, rerr := readBlock(r)
		if errors.Is(rerr, io.EOF) || IsTorn(rerr) {
			return lastLSN, validEnd, nil
		}
		if rerr != nil {
			return lastLSN, validEnd, fmt.Errorf("persist: read wal segment for scan: %w", rerr)
		}
		if typ != BlockWALRecord {
			return lastLSN, validEnd, fmt.Errorf("persist: unexpected block type %d in wal segment", typ)
		}
		rec, derr := decodeWALRecord(payload)
		if derr != nil {
			return lastLSN, validEnd, nil
		}
		lastLSN = rec.LSN
		validEnd += int64(headerSize + len(payload) + 4)
	}
}
