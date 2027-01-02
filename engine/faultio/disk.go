package faultio

import (
	"errors"
	"fmt"
	"maps"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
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
// could be counted wrong. With LoseNames it also keeps the name that each file
// had when its folder was last synced.
//
// Files are followed by identity (os.SameFile) and not by name. The hard state,
// the snapshots and the manifest are replaced by writing a temporary file,
// syncing it and renaming it into place, so at crash time the name a file was
// opened under is gone. A Disk that went by names would skip those files, and a
// missing fsync in raft.SaveHardState would not show.
type Disk struct {
	mu      sync.Mutex
	tracked []*trackedFile
	handles []*diskFile
	crashed bool
	// barrier is how a Sync reaches the medium. It is a field so that a test can
	// give one that fails. A barrier that fails must leave the durable mark where
	// it was, and no ordinary file can be made to fail its fsync while it still
	// answers Stat.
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

	// holes makes a crash also lose parts from the middle of what was not synced.
	// See LeaveHoles. holed counts the files where it left one.
	holes *rand.Rand
	holed int

	// loseNames makes a crash also undo the names that nobody made durable. See
	// LoseNames. seen has the folders whose files are tracked already.
	loseNames bool
	seen      map[string]bool
	folders   []*newFolder
}

// newFolder is a folder that was not there when the Disk was told of it.
type newFolder struct {
	path  string
	named bool // the folder that holds it was synced after it was made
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
	home    string      // its name when its folder was last synced, or none
	kept    *os.File    // reads it, also once it has lost its name
}

// NewDisk returns a Disk with nothing on it.
func NewDisk() *Disk { return &Disk{barrier: (*os.File).Sync} }

// SkipRealSync leaves the real files out of Sync, which then only moves the mark
// of the Disk. The mark is all that a crash looks at, so a simulation that syncs
// thousands of times loses nothing with it and is many times faster.
func (d *Disk) SkipRealSync() { d.barrier = func(*os.File) error { return nil } }

// LoseNames makes the crash of this Disk undo names too. Creating, renaming or
// removing a file writes in its folder, and what did not reach the medium before
// the power went is as if it had not been done: a new file is gone, whatever was
// synced inside it, and one that was replaced or removed is back. Real file
// systems often keep it, and none has to. The policy of the crash says for each
// name which of the two it is. LoseNames goes before the first file is opened.
//
// A new folder can go in the same way, with all that it holds. The Disk does not
// see how one is made, so the ones that the test expects to be new are named
// here, before they exist.
func (d *Disk) LoseNames(folders ...string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.loseNames = true
	d.seen = map[string]bool{}
	for _, f := range folders {
		if _, err := os.Lstat(f); !errors.Is(err, os.ErrNotExist) {
			panic("faultio: " + f + " is there already, so it is not a new folder")
		}
		d.folders = append(d.folders, &newFolder{path: filepath.Clean(f)})
	}
}

// LeaveHoles makes the crash of this Disk also lose parts from the middle of
// what was not synced, and not only the end of it. A drive writes its sectors
// in an order of its own, so a later part of a file can be there without an
// earlier one, which then reads as zeros. For each file, rng draws how long the
// parts are, from one byte to 512, and which of them are missing.
//
// The sectors of a drive have 512 bytes or more, and a record can begin at any
// byte of one. Shorter parts stand for that: a few seeds are enough to cut a
// record at each of its bytes.
func (d *Disk) LeaveHoles(rng *rand.Rand) { d.holes = rng }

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

// Holes reports in how many files the crash took a part and left a later one.
func (d *Disk) Holes() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.holed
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
	if dir := filepath.Dir(path); d.loseNames && !d.seen[dir] {
		if err := d.track(dir); err != nil {
			return nil, err
		}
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
		if tf, err = d.follow(path, fi); err != nil {
			_ = f.Close()
			return nil, err
		}
		if created {
			tf.home = ""
		}
	} else {
		// A file the Disk already knows. Its durable mark carries over, because
		// what an earlier handle never synced does not become durable by being
		// opened again. The mark never stays above the size, though. A file
		// opened with O_TRUNC is empty, and with the old mark a crash would keep
		// bytes of the new content that nobody synced.
		tf.durable = min(tf.durable, fi.Size())
		tf.path, tf.dir = path, filepath.Dir(path)
	}

	df := &diskFile{disk: d, f: f, tf: tf}
	d.handles = append(d.handles, df)
	return df, nil
}

// follow begins to track a file that has this name, as one that was there before.
func (d *Disk) follow(path string, fi os.FileInfo) (*trackedFile, error) {
	kept, err := os.Open(path) //nolint:gosec // path is built from a caller-provided data dir, not untrusted input
	if err != nil {
		return nil, fmt.Errorf("faultio: open to keep: %w", err)
	}
	tf := &trackedFile{info: fi, dir: filepath.Dir(path), path: path, durable: fi.Size(), home: path, kept: kept}
	d.tracked = append(d.tracked, tf)
	return tf, nil
}

// track follows every file that a folder has before this Disk opens the first one
// in it, because an engine can replace or remove one that it never opened here.
func (d *Disk) track(dir string) error {
	d.seen[dir] = true
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil //nolint:nilerr // the open that comes next says what is wrong with the folder
	}
	for _, e := range entries {
		if !e.Type().IsRegular() {
			continue
		}
		fi, err := e.Info()
		if err != nil {
			return fmt.Errorf("faultio: stat what a folder had: %w", err)
		}
		if _, err := d.follow(filepath.Join(dir, e.Name()), fi); err != nil {
			return err
		}
	}
	return nil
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

// size is how long the file is now, with a name or without one.
func (tf *trackedFile) size() (int64, error) {
	fi, err := tf.kept.Stat()
	if err != nil {
		return 0, fmt.Errorf("faultio: stat what was kept: %w", err)
	}
	return fi.Size(), nil
}

// writeAgain puts the first size bytes of the file under a name that it lost.
func (tf *trackedFile) writeAgain(name string, size int64) error {
	content := make([]byte, size)
	if _, err := tf.kept.ReadAt(content, 0); err != nil && size > 0 {
		return err
	}
	return os.WriteFile(name, content, tf.info.Mode().Perm())
}

// binding is what a name stood for when its folder was last synced, and what it
// stands for now. Either can be nothing.
type binding struct{ was, now *trackedFile }

// names gives the binding of every name that a tracked file has or had. On a Disk
// that does not lose names, what a name stood for is what it stands for.
func (d *Disk) names() map[string]*binding {
	names := map[string]*binding{}
	of := func(name string) *binding {
		if names[name] == nil {
			names[name] = &binding{}
		}
		return names[name]
	}
	for _, tf := range d.tracked {
		// A file that has been unlinked by now has no name: a checkpoint
		// reclaimed it.
		now, _, there := tf.resolve()
		if there {
			of(now).now = tf
		}
		if d.loseNames && tf.home != "" {
			of(tf.home).was = tf
		} else if !d.loseNames && there {
			of(now).was = tf
		}
	}
	return names
}

// syncNames makes the names of a folder durable. A file that has none left there
// is gone for good.
func (d *Disk) syncNames(folder string) {
	d.tracked = slices.DeleteFunc(d.tracked, func(tf *trackedFile) bool {
		if tf.dir != folder {
			return false
		}
		now, _, there := tf.resolve()
		if !there {
			_ = tf.kept.Close()
			return true
		}
		tf.path, tf.home = now, now
		return false
	})
}

// Crash simulates a power loss: every file the Disk handed out is cut back to
// an offset the policy chooses inside its unsynced region, and the Disk dies,
// so nothing can write to it afterward.
//
// Files are visited in the order of their names, and not in the one in which
// the engine happened to open them, because a policy that draws from a seeded
// generator has to produce the same cut on every run.
//
// A file that was renamed is found under its new name and cut there. On a Disk
// that loses names, the policy says first which of the two it has. On one that
// leaves holes, what the policy leaves of a file can have them.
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
	defer func() {
		for _, tf := range d.tracked {
			_ = tf.kept.Close()
		}
	}()

	names := d.names()
	order := slices.Sorted(maps.Keys(names))
	ask := func(name string, durable, size int64) (int64, error) {
		at := cut(name, durable, size)
		if at < durable || at > size {
			return 0, fmt.Errorf("faultio: cut policy returned %d outside [%d, %d] for %s", at, durable, size, name)
		}
		return at, nil
	}
	note := func(name string, bytes int64) {
		d.bytesCut += bytes
		d.cutPaths = append(d.cutPaths, name)
	}

	// First the names. What each one stands for after the crash is in after.
	after := map[string]*trackedFile{}
	for _, name := range order {
		b := names[name]
		after[name] = b.now
		if b.was == b.now {
			continue
		}
		stays, err := ask(name, 0, 1)
		if err != nil {
			return err
		}
		if stays == 1 {
			continue
		}
		after[name] = b.was
		if b.now != nil {
			size, err := b.now.size()
			if err != nil {
				return err
			}
			note(name, size)
			if err := os.Remove(name); err != nil {
				return fmt.Errorf("faultio: remove %s at crash: %w", name, err)
			}
		}
	}

	// Then what is left in each file.
	for _, name := range order {
		tf := after[name]
		if tf == nil {
			continue
		}
		size, err := tf.size()
		if err != nil {
			return err
		}
		at, err := ask(name, min(tf.durable, size), size)
		if err != nil {
			return err
		}
		if tf != names[name].now {
			err = tf.writeAgain(name, at)
		} else if at < size {
			err = os.Truncate(name, at)
		}
		missing := int64(0)
		if err == nil && d.holes != nil {
			missing, err = d.punch(name, min(tf.durable, size), at)
		}
		if err != nil {
			return fmt.Errorf("faultio: leave %s at crash: %w", name, err)
		}
		if lost := size - at + missing; lost > 0 {
			note(name, lost)
		}
	}
	for _, nf := range d.folders {
		if nf.named {
			continue
		}
		stays, err := ask(nf.path, 0, 1)
		if err == nil && stays == 0 {
			err = os.RemoveAll(nf.path)
		}
		if err != nil {
			return fmt.Errorf("faultio: undo the folder %s at crash: %w", nf.path, err)
		}
	}
	return nil
}

// punch puts zeros in some parts of a file between two offsets, and returns how
// many bytes it took. One file of three keeps all of them.
func (d *Disk) punch(name string, from, to int64) (int64, error) {
	if from >= to || d.holes.IntN(3) == 0 {
		return 0, nil
	}
	f, err := os.OpenFile(name, os.O_WRONLY, 0) //nolint:gosec // a file that the Disk opened before
	if err != nil {
		return 0, err
	}
	part, took, hole := int64(1)<<d.holes.IntN(10), int64(0), false
	for at := from; at < to && err == nil; {
		end := min(at-at%part+part, to)
		if d.holes.IntN(2) == 0 {
			_, err = f.WriteAt(make([]byte, end-at), at)
			took += end - at
		} else if took > 0 {
			hole = true
		}
		at = end
	}
	if hole {
		d.holed++
	}
	return took, errors.Join(err, f.Close())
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
// On a Disk that loses names, the policy is also asked about each name that
// changed since its folder was synced, with durable 0 and size 1. With 0 the name
// goes back to what it was, and with 1 the change stays.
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
		df.disk.syncNames(df.folder)
		for _, nf := range df.disk.folders {
			if _, err := os.Lstat(nf.path); err == nil && filepath.Dir(nf.path) == df.folder {
				nf.named = true
			}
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
