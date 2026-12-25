package faultio

import (
	"errors"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"sort"
	"sync"
)

// ErrPowerLost is what a crashed Disk returns to anything that tries to keep
// writing. A machine that lost power does not accept writes, and refusing them
// is what stops a test from continuing inside a world that no longer exists.
var ErrPowerLost = errors.New("faultio: the simulated machine lost power")

// Disk is a fault-injecting stand-in for the file system underneath a durable
// write path. It is a test instrument: nothing in production opens one.
//
// It writes through. Every Write reaches the real file immediately, exactly
// as a write(2) reaches the page cache, so a concurrent reader sees what it
// would see in production. What the Disk adds is a single number per file,
// the size at the last Sync that returned, which is the fsync boundary
// itself. Crash cuts each file back into the region past that number. The
// number comes from Stat and not from counting the bytes on the way, which
// could be counted wrong.
//
// Files are followed by identity (os.SameFile) and not by name. The hard state,
// the snapshots and the manifest are replaced by writing a temporary file,
// syncing it and renaming it into place, so at crash time the name a file was
// opened under is gone. A Disk that went by names would skip those files, and a
// missing fsync in raft.SaveHardState would not show.
type Disk struct {
	mu      sync.Mutex
	mode    SyncMode
	tracked []*trackedFile
	handles []*diskFile
	crashed bool
	// barrier is how a Sync reaches the medium, and the mode picks it. It is a
	// field so that a test can give one that fails. A barrier that fails must
	// leave the durable mark where it was, and no ordinary file can be made to
	// fail its fsync while it still answers Stat.
	barrier func(*os.File) error

	// armed counts writes remaining before an armed crash fires; zero means no
	// crash is armed. See ArmCrashAfter for why cutting power mid-stream is the
	// case that matters rather than a convenience.
	armed  int
	armCut CutPolicy
	writes int
	// bytesCut is how much the crash actually removed and cutPaths is where
	// from. A durability test reads them to prove the injector did something,
	// and to prove it did it to the file that carries the claim, because a
	// green obtained from an injector that removed nothing, or that removed
	// bytes from somewhere irrelevant, is the failure this package was built to
	// retire.
	bytesCut int64
	cutPaths []string

	// loseNames makes a crash also remove the files whose names nobody made
	// durable. See LoseNames.
	loseNames bool
}

// trackedFile is one file on the simulated disk. It is identified by what
// os.SameFile compares rather than by a path, so a rename moves it instead of
// losing it, and a name that now holds a different file does not inherit the
// durability of the one before.
type trackedFile struct {
	info    os.FileInfo // identity at open time, the argument to os.SameFile
	dir     string      // where to look for it if its name no longer resolves
	path    string      // the name it was opened under, the first place to look
	durable int64       // size at its last Sync that returned
	named   bool        // it was there before, or its folder was synced since
}

// NewDisk returns a Disk whose files sync with the given mode.
func NewDisk(mode SyncMode) *Disk {
	d := &Disk{mode: mode}
	d.barrier = d.realBarrier
	return d
}

// realBarrier is the barrier the mode asks for.
func (d *Disk) realBarrier(f *os.File) error {
	if d.mode == SyncFull {
		return FullSync(f)
	}
	return f.Sync()
}

// LoseNames makes the crash of this Disk remove every file that was created on it
// and whose folder was not synced since. Creating a file writes its name in the
// folder, and a name that never reached the medium is lost with the power,
// whatever was synced inside the file. Real file systems often keep it, and
// none has to.
func (d *Disk) LoseNames() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.loseNames = true
}

// Opener returns the Opener to hand to the code under test. A folder opened with
// it to be synced goes through the Disk too.
func (d *Disk) Opener() Opener {
	return func(path string, flag int, perm os.FileMode) (File, error) {
		return d.open(path, flag, perm)
	}
}

// Crashed reports whether this Disk has already lost power.
func (d *Disk) Crashed() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.crashed
}

// Writes reports how many writes have reached this Disk, which is what a test
// measures on a first pass so it can arm a crash inside the second.
func (d *Disk) Writes() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.writes
}

// BytesCut reports how many bytes the crash removed, which is how a test proves
// the fault was real before it reads anything into the survival it observed.
func (d *Disk) BytesCut() int64 {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.bytesCut
}

// CutPaths reports which files lost bytes to the crash, in the sorted order
// Crash visited them. It is how a test states which file its fault landed on
// instead of inferring it from a byte count.
func (d *Disk) CutPaths() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string(nil), d.cutPaths...)
}

// ArmCrashAfter cuts the power once the given number of further writes have
// landed, rather than waiting for the caller to ask.
//
// An engine that syncs before it acknowledges has nothing unsynced while it is
// at rest, so a crash there removes nothing and proves nothing. An armed crash
// lands between a record reaching the page cache and its fsync, where there is
// unsynced data: a record that was never acknowledged.
//
// The write that trips the crash still succeeds and reports its bytes, because
// it did reach the page cache. What fails is everything after it, starting with
// the fsync that would have made it durable.
func (d *Disk) ArmCrashAfter(writes int, cut CutPolicy) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.crashed {
		return ErrPowerLost
	}
	if writes <= 0 {
		return fmt.Errorf("faultio: ArmCrashAfter needs a positive write count, got %d", writes)
	}
	d.armed, d.armCut = writes, cut
	return nil
}

func (d *Disk) open(path string, flag int, perm os.FileMode) (File, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.crashed {
		return nil, ErrPowerLost
	}
	_, serr := os.Lstat(path)
	created := errors.Is(serr, os.ErrNotExist)
	f, err := os.OpenFile(path, flag, perm) //nolint:gosec // path is built from a caller-provided data dir, not untrusted input
	if err != nil {
		return nil, err
	}
	fi, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("faultio: stat at open: %w", err)
	}
	if fi.IsDir() {
		df := &diskFile{disk: d, f: f, folder: filepath.Clean(path)}
		d.handles = append(d.handles, df)
		return df, nil
	}

	tf := d.trackedByIdentity(fi)
	if tf == nil {
		tf = &trackedFile{info: fi, dir: filepath.Dir(path), path: path, durable: fi.Size(), named: !created}
		d.tracked = append(d.tracked, tf)
	} else {
		// A file the Disk already knows. Its durable mark carries over, because
		// what an earlier handle never synced does not become durable by being
		// opened again. The mark never stays above the size, though. A file
		// opened with O_TRUNC is empty, and so is a new one that the file
		// system gave the inode of a file that was removed, which has the same
		// identity. With the old mark, a crash would keep bytes of the new
		// content that nobody synced.
		tf.durable = min(tf.durable, fi.Size())
		tf.named = tf.named && !created
		tf.path, tf.dir = path, filepath.Dir(path)
	}

	df := &diskFile{disk: d, f: f, tf: tf}
	d.handles = append(d.handles, df)
	return df, nil
}

// trackedByIdentity finds the record for a file the Disk has already seen, or
// nil. It is linear over the files one scenario touches, which is a handful.
func (d *Disk) trackedByIdentity(fi os.FileInfo) *trackedFile {
	for _, tf := range d.tracked {
		if os.SameFile(tf.info, fi) {
			return tf
		}
	}
	return nil
}

// resolve returns where a tracked file lives now. It tries the name it was
// opened under first, then scans the directory for its identity, which is how a
// file that was fsynced under a temp name and renamed into place is found. A
// file that has been unlinked resolves to ok=false and is left alone.
func (tf *trackedFile) resolve() (string, os.FileInfo, bool) {
	if fi, err := os.Stat(tf.path); err == nil && os.SameFile(tf.info, fi) {
		return tf.path, fi, true
	}
	entries, err := os.ReadDir(tf.dir)
	if err != nil {
		return "", nil, false
	}
	for _, e := range entries {
		p := filepath.Join(tf.dir, e.Name())
		fi, serr := os.Stat(p)
		if serr == nil && os.SameFile(tf.info, fi) {
			return p, fi, true
		}
	}
	return "", nil, false
}

// Crash simulates a power loss: every file the Disk handed out is cut back to
// an offset the policy chooses inside its unsynced region, and the Disk dies,
// so nothing can write to it afterward.
//
// Files are visited in the order of their names, and not in the one in which
// the engine happened to open them, because a policy that draws from a seeded
// generator has to produce the same cut on every run.
//
// A file that has been unlinked by now is skipped: a checkpoint reclaiming a
// covered segment leaves nothing to cut. A file that was renamed is found under
// its new name and cut there.
//
// The policy is called with the Disk's lock held, so a policy that calls back
// into the Disk deadlocks. See CutPolicy.
func (d *Disk) Crash(cut CutPolicy) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.crashed {
		return ErrPowerLost
	}
	return d.crashLocked(cut)
}

// crashLocked is Crash with the lock already held, which is how an armed crash
// fires from inside a write.
func (d *Disk) crashLocked(cut CutPolicy) error {
	d.crashed = true
	d.armed = 0

	// Every descriptor goes with the machine, not just the newest one per name.
	// Closing them all also means no handle can write past a truncation and
	// punch a hole in a file the crash just cut.
	for _, df := range d.handles {
		_ = df.f.Close()
	}

	// Resolve where each tracked file lives now, then sort by that name. Order
	// has to be a function of the scenario and not of anything else, because a
	// policy drawing from a seeded generator must produce the same cut on every
	// run, and the tracking order would leak whatever order the engine happened
	// to open things in.
	type victim struct {
		path string
		size int64
		tf   *trackedFile
	}
	victims := make([]victim, 0, len(d.tracked))
	for _, tf := range d.tracked {
		path, fi, ok := tf.resolve()
		if !ok {
			continue // unlinked: a checkpoint reclaimed it, and there is nothing to cut
		}
		victims = append(victims, victim{path: path, size: fi.Size(), tf: tf})
	}
	sort.Slice(victims, func(i, j int) bool { return victims[i].path < victims[j].path })

	for _, v := range victims {
		if d.loseNames && !v.tf.named {
			if err := os.Remove(v.path); err != nil {
				return fmt.Errorf("faultio: remove %s at crash: %w", v.path, err)
			}
			d.bytesCut += v.size
			d.cutPaths = append(d.cutPaths, v.path)
			continue
		}
		durable := v.tf.durable
		if durable > v.size {
			durable = v.size
		}
		at := cut(v.path, durable, v.size)
		if at < durable || at > v.size {
			return fmt.Errorf("faultio: cut policy returned %d outside [%d, %d] for %s", at, durable, v.size, v.path)
		}
		if at < v.size {
			if err := os.Truncate(v.path, at); err != nil {
				return fmt.Errorf("faultio: truncate %s at crash: %w", v.path, err)
			}
			d.bytesCut += v.size - at
			d.cutPaths = append(d.cutPaths, v.path)
		}
	}
	return nil
}

// CutPolicy decides how much of one file's unsynced region survives the crash.
// durable is the size at that file's last Sync, size is its size right now, and
// the returned offset must land in [durable, size]. Returning durable loses the
// whole unsynced region; returning size loses nothing.
//
// A policy is never allowed below durable, and Crash rejects one that tries:
// everything at or under durable was fsynced. Losing it would model a
// filesystem that eats acknowledged data, and that is a different claim.
//
// A policy must not use the Disk. Crash holds the lock of the Disk while it
// calls the policy, and that lock is not reentrant, so a call to Crashed,
// Writes, BytesCut or to one of its files would hang.
type CutPolicy func(path string, durable, size int64) int64

// LoseAllUnsynced cuts every file back to its last fsync. This is the harshest
// reading of a power cut and the cheapest to reason about.
//
// It has one cost worth knowing before choosing it. Under FsyncAlways each
// record is fsynced whole, so the cut always lands on a record boundary and the
// torn-tail recovery path never runs.
func LoseAllUnsynced() CutPolicy {
	return func(_ string, durable, _ int64) int64 { return durable }
}

// LoseSuffixAt cuts at a point drawn uniformly from the unsynced region, which
// models a writeback that got partway through. The cut lands inside a record as
// often as not, so this exercises the torn-tail path that LoseAllUnsynced never
// reaches, and it still cannot touch an acknowledged write: acknowledgement
// comes after the fsync, so everything acknowledged is at or below durable.
// Prefer it whenever the torn-tail path is part of what is under test.
//
// The generator is the caller's, so a seed reproduces the whole scenario.
func LoseSuffixAt(rng *rand.Rand) CutPolicy {
	return func(_ string, durable, size int64) int64 {
		gap := size - durable
		if gap <= 0 {
			return durable
		}
		return durable + rng.Int64N(gap+1)
	}
}

// diskFile is one handle a Disk handed out. The durability mark lives on the
// trackedFile it points at, not here, so two handles on the same file agree
// about what has crossed the barrier.
type diskFile struct {
	disk   *Disk
	f      *os.File
	tf     *trackedFile
	folder string // its path when it is a folder, which has no tf
}

func (df *diskFile) Write(p []byte) (int, error) {
	df.disk.mu.Lock()
	defer df.disk.mu.Unlock()
	if df.disk.crashed {
		return 0, ErrPowerLost
	}
	n, err := df.f.Write(p)
	if err != nil {
		return n, err
	}
	df.disk.writes++
	if df.disk.armed > 0 {
		df.disk.armed--
		if df.disk.armed == 0 {
			if cerr := df.disk.crashLocked(df.disk.armCut); cerr != nil {
				return n, cerr
			}
		}
	}
	return n, nil
}

func (df *diskFile) Seek(offset int64, whence int) (int64, error) {
	df.disk.mu.Lock()
	defer df.disk.mu.Unlock()
	if df.disk.crashed {
		return 0, ErrPowerLost
	}
	return df.f.Seek(offset, whence)
}

// Sync issues the real barrier and only then moves the durable mark, so a
// barrier that fails leaves the mark where it was, which is what the caller's
// error handling assumes.
func (df *diskFile) Sync() error {
	df.disk.mu.Lock()
	defer df.disk.mu.Unlock()
	if df.disk.crashed {
		return ErrPowerLost
	}
	if err := df.disk.barrier(df.f); err != nil {
		return err
	}
	if df.folder != "" {
		for _, tf := range df.disk.tracked {
			tf.named = tf.named || tf.dir == df.folder
		}
		return nil
	}
	fi, err := df.f.Stat()
	if err != nil {
		return fmt.Errorf("faultio: stat after sync: %w", err)
	}
	df.tf.durable = fi.Size()
	return nil
}

// Close after a crash reports success. The descriptor died with the machine,
// and closing is not a durability event, so failing here would only make
// cleanup paths report a fault that did not happen.
func (df *diskFile) Close() error {
	df.disk.mu.Lock()
	defer df.disk.mu.Unlock()
	if df.disk.crashed {
		return nil
	}
	return df.f.Close()
}
