// Package drive is a disk with a cache, for the tests of what a loss of power
// leaves under a real file system.
//
// faultio.Disk stands where the engine writes its files, and has to know what a
// file system does with them. Here the file system is the one of the kernel,
// and what is simulated is the device under it. A Drive is a file that a loop
// device takes for its disk, and it keeps every write and every flush that the
// device gets. When the power goes, the writes before the last flush are there.
// Of the ones after it any part can be, sector by sector, because a drive
// empties its cache in an order of its own. Left mounts what is there after the
// power went at a moment, and a test can ask for as many moments of one run as
// it wants.
//
// The two do not take the place of each other. A file system does more than it
// has to: ext4, xfs and btrfs keep the name of a new file when the file is
// synced, and a missing sync of its folder can only be seen with faultio.Disk.
// A sector has 4096 bytes here, as in most drives of today, and the holes of
// faultio.Disk can begin at any byte.
//
// The kernel reads and writes the file through FUSE. Mounting needs root, so
// the tests that use a Drive run only when Var says over which file systems.
// They also need mounts of their own, which unshare -m gives them. A program
// that copies the mounts of the machine, as the ones that make containers do,
// would keep a drive busy after its test, and a test that is killed would leave
// its mounts behind.
package drive

import (
	"errors"
	"fmt"
	"maps"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const (
	// Var names the file systems that the tests go over, like ext4,xfs,btrfs. They
	// run as root, and need the command that makes each one.
	Var = "NAYLAMP_DRIVES"
	// SeedsVar is how many runs each test makes over each of them.
	SeedsVar = "NAYLAMP_DRIVE_SEEDS"
)

// sectorSize is what a drive writes whole or not at all.
const sectorSize = 4096

// kinds has about the smallest size that each file system takes, and how it is
// made without reading or writing more than it has to.
var kinds = map[string]struct {
	size int64
	how  string
}{
	"ext4":  {24 << 20, "-q -F -E nodiscard,lazy_itable_init=0,lazy_journal_init=0"},
	"xfs":   {304 << 20, "-q -f -K"},
	"btrfs": {112 << 20, "-q -f -K -M"},
}

// Each runs a test over each file system that Var names, with the number of
// runs that SeedsVar gives, or that many. It skips the test when Var is not
// there.
func Each(t *testing.T, seeds uint64, f func(t *testing.T, kind string, seeds uint64)) {
	t.Helper()
	if os.Getenv(Var) == "" {
		t.Skipf("%s is not set, and this test mounts file systems", Var)
	}
	// Some containers do not say which mounts the first process has.
	if first, err := os.Readlink("/proc/1/ns/mnt"); err == nil {
		if mine, err := os.Readlink("/proc/self/ns/mnt"); err != nil || mine == first {
			t.Fatalf("this test mounts file systems, and needs mounts of its own: run it with unshare -m (%v)", err)
		}
	}
	if env := os.Getenv(SeedsVar); env != "" {
		n, err := strconv.ParseUint(env, 10, 32)
		if err != nil || n < 1 {
			t.Fatalf("%s=%q is not a number from 1 on", SeedsVar, env)
		}
		seeds = n
	}
	for kind := range strings.SplitSeq(os.Getenv(Var), ",") {
		t.Run(kind, func(t *testing.T) { f(t, kind, seeds) })
	}
}

// Log is the order in which the drives of a test get their writes and their
// flushes. A moment is how many of them there were, so it is the same one for
// all the drives.
type Log struct {
	mu     sync.Mutex
	events []event
}

// event is a write to a drive. With no size it is a flush.
type event struct {
	drive *Drive
	at    int64
	size  int
	data  []byte // none when they are all zeros
}

// Now is this moment.
func (l *Log) Now() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.events)
}

func (l *Log) add(e event) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.events = append(l.events, e)
}

// Drive is one disk, with a file system on it that is mounted.
type Drive struct {
	t    testing.TB
	log  *Log
	kind string
	size int64

	file   string     // what the loop device takes for its disk
	dir    string     // where the file system is mounted
	kernel int        // where the kernel asks for the reads and the writes of the file
	served chan error // how that ended
	closed bool

	mu  sync.Mutex // over now
	now image      // what the kernel reads

	// What Left had at its last moment: that many events of the log, what was
	// flushed by then, and what was in the cache.
	events  int
	flushed image
	cache   []event
}

// New makes a drive with a new file system of that kind on it. The options are
// the ones of mount.
func New(t testing.TB, log *Log, kind string, options ...string) *Drive {
	t.Helper()
	is, known := kinds[kind]
	if !known {
		t.Fatalf("drive: no file system is called %q here", kind)
	}
	at := t.TempDir()
	d := &Drive{t: t, log: log, kind: kind, size: is.size, file: filepath.Join(at, "disk"), dir: filepath.Join(at, "mnt"), served: make(chan error, 1), now: image{}, flushed: image{}}
	if err := errors.Join(os.Mkdir(d.dir, 0o700), os.WriteFile(d.file, nil, 0o600)); err != nil {
		t.Fatalf("drive: %v", err)
	}
	if err := d.serve(); err != nil {
		t.Fatalf("drive: %v", err)
	}
	t.Cleanup(func() {
		// A test that stopped can have left files open.
		if !d.closed {
			_ = syscall.Unmount(d.dir, syscall.MNT_DETACH)
			_ = syscall.Unmount(d.file, syscall.MNT_DETACH)
		}
	})
	if err := run("mkfs."+kind, append(strings.Fields(is.how), d.file)...); err != nil {
		t.Fatalf("drive: %v", err)
	}
	if err := mount(kind, d.file, d.dir, options...); err != nil {
		t.Fatalf("drive: %v", err)
	}
	return d
}

// Dir is the folder where the file system is mounted.
func (d *Drive) Dir() string { return d.dir }

// Close takes the file system and the drive away. No file of it may be open.
// What the log has stays, which is all that Left needs.
func (d *Drive) Close() {
	d.t.Helper()
	if err := errors.Join(unmount(d.dir), unmount(d.file)); err != nil {
		d.t.Fatalf("drive: close it: %v", err)
	}
	d.closed = true
	if err := <-d.served; err != nil {
		d.t.Fatalf("drive: %v", err)
	}
}

// Left mounts what the drive has after its power went at that moment, runs f
// with the folder where it is, and takes it away. What f writes stays nowhere.
// rng draws what was left of the cache: nothing, all of it, its first writes,
// any of them, or any sector of any of them. It reports whether the cache had
// something.
//
// The drive has to be closed, because what is left of a file system has the
// same identity as the file system. Moments in ascending order are quicker.
func (d *Drive) Left(moment int, rng *rand.Rand, f func(dir string)) bool {
	d.t.Helper()
	left := d.left(moment, rng)
	at := d.t.TempDir()
	file, dir := filepath.Join(at, "disk"), filepath.Join(at, "mnt")
	err := errors.Join(os.Mkdir(dir, 0o700), left.save(file, d.size))
	if err == nil {
		err = mount(d.kind, file, dir)
	}
	if err != nil {
		d.t.Fatalf("drive: what is left at moment %d: %v", moment, err)
	}
	defer func() {
		if err := errors.Join(unmount(dir), os.Remove(file)); err != nil {
			d.t.Errorf("drive: take away what is left: %v", err)
		}
	}()
	f(dir)
	return len(d.cache) > 0
}

func (d *Drive) left(moment int, rng *rand.Rand) image {
	if moment < d.events {
		d.events, d.flushed, d.cache = 0, image{}, nil
	}
	d.log.mu.Lock()
	more := d.log.events[d.events:moment]
	d.log.mu.Unlock()
	d.events = moment
	for _, e := range more {
		switch {
		case e.drive != d:
		case e.size > 0:
			d.cache = append(d.cache, e)
		default:
			for _, w := range d.cache {
				d.flushed.write(w.data, w.size, w.at)
			}
			d.cache = nil
		}
	}

	left := maps.Clone(d.flushed)
	how, first := rng.IntN(5), rng.IntN(len(d.cache)+1)
	for n, w := range d.cache {
		for from := 0; from < w.size; {
			to := w.size
			if how == 4 {
				to = min(to, from+sectorSize-int((w.at+int64(from))%sectorSize))
			}
			stays := how == 1
			switch how {
			case 2:
				stays = n < first
			case 3, 4:
				stays = rng.IntN(2) == 0
			}
			if stays {
				left.write(w.part(from, to), to-from, w.at+int64(from))
			}
			from = to
		}
	}
	return left
}

// part is the bytes of a write between two places, or none when they are zeros.
func (e event) part(from, to int) []byte {
	if e.data == nil {
		return nil
	}
	return e.data[from:to]
}

// image is what a disk holds, by sectors. One that is not there is of zeros.
type image map[int64][]byte

// write puts data there, or that many zeros when there is none.
func (i image) write(data []byte, size int, at int64) {
	for done := 0; done < size; {
		n, in := (at+int64(done))/sectorSize, int((at+int64(done))%sectorSize)
		length := min(sectorSize-in, size-done)
		if old, there := i[n]; there || data != nil {
			// A new sector and not the one that is there, which a clone can have too.
			sector := make([]byte, sectorSize)
			copy(sector, old)
			if data == nil {
				clear(sector[in : in+length])
			} else {
				copy(sector[in:], data[done:done+length])
			}
			i[n] = sector
		}
		done += length
	}
}

func (i image) read(to []byte, at int64) {
	for done := 0; done < len(to); {
		n, in := (at+int64(done))/sectorSize, int((at+int64(done))%sectorSize)
		length := min(sectorSize-in, len(to)-done)
		if sector, there := i[n]; there {
			copy(to[done:done+length], sector[in:])
		} else {
			clear(to[done : done+length])
		}
		done += length
	}
}

func (i image) save(file string, size int64) error {
	f, err := os.OpenFile(file, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600) //nolint:gosec // a file of the test
	if err != nil {
		return err
	}
	err = f.Truncate(size)
	for n, sector := range i {
		if err == nil {
			_, err = f.WriteAt(sector, n*sectorSize)
		}
	}
	return errors.Join(err, f.Close())
}

func mount(kind, file, dir string, options ...string) error {
	return run("mount", "-t", kind, "-o", strings.Join(append([]string{"loop"}, options...), ","), file, dir)
}

// unmount waits for a while for the last one that uses what is mounted there.
// The loop device lets its file go a moment after its file system is gone.
func unmount(path string) error {
	for wait := time.Millisecond; ; wait *= 2 {
		err := syscall.Unmount(path, 0)
		if !errors.Is(err, syscall.EBUSY) || wait > 4*time.Second {
			return os.NewSyscallError("unmount "+path, err)
		}
		time.Sleep(wait)
	}
}

func run(name string, args ...string) error {
	out, err := exec.Command(name, args...).CombinedOutput() //nolint:gosec // the commands are the ones of this file
	if err != nil {
		return fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return nil
}
