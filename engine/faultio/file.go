// Package faultio is the seam between Naylamp's durable write paths and the
// files they write to, plus the fault injector that makes the durability claim
// falsifiable.
//
// Two things live here and they are not the same thing.
//
// The seam is production code. File is the subset of *os.File that the WAL and
// the Raft entry log actually use, and Opener is how they get one. OSOpener hands
// back the *os.File itself, so the production path gains an interface dispatch
// and nothing else: no wrapper and no buffering of its own.
//
// The injector is a test instrument. Disk hands out files that write straight
// through to the real filesystem while remembering, per file, the size at the
// last Sync that returned. Crash cuts every file back into its unsynced region,
// which is what a machine that lost power leaves behind. Without it the crash
// tests cannot tell an engine that fsyncs from one that does not, because
// dropping a Go handle does not evict the operating system's page cache.
//
// # What the model covers, and what it does not
//
// Covered: the loss of bytes written and not fsynced, with Sync as the barrier.
// Everything before a Sync that returned survives; anything after it may not.
// Files are independent of each other.
//
// Not covered, and each of these is a separate axis:
//
//  1. Reordering. This is the prefix crash model, the standard one in the
//     literature: a crash state is a prefix of what was written. A real device
//     or writeback can persist a later page and lose an earlier one, leaving a
//     hole, and this package never produces that state. Along the ordering axis
//     the model is strictly poorer than reality, so a green here is a green
//     about prefixes, not about every crash the hardware can produce.
//  2. The drive's volatile cache. The model assumes that Sync is a real barrier.
//     The one of os.File asks the drive to flush its cache: with fsync(2) on
//     Linux, and on macOS, where fsync(2) does not ask for that, with
//     F_FULLFSYNC. On a volume that has no F_FULLFSYNC, such as a network share,
//     it is fsync(2) there too. Whether the drive obeys cannot be seen from here.
//  3. Names. The model takes the creation, the rename and the removal of a file
//     as durable the instant they happen, which is optimistic. On a Disk that is
//     asked to with LoseNames, a crash undoes the ones that no sync of the folder
//     came after.
//  4. Torn sectors, bit rot and partial page writes, which are already the job
//     of the byte-sabotage tests in engine/persist.
//  5. A sync that fails. Linux can drop the bytes that it could not write, show
//     them to the next process from its memory, and let the sync of that one
//     succeed. A node stops at the first sync that fails, and the next start
//     cannot know that it did.
package faultio

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// File is what a durable write path needs from the file it appends to. It is
// deliberately the union of what the two carriers use and nothing more.
//
// Write, Sync and Close are self-evident. Seek is here for one caller and one
// reason: raft.OpenStorage reopens the active segment with O_RDWR and seeks to
// the end to learn its size and to position the write offset (storage.go). The
// WAL opens with O_APPEND and never seeks. Truncate is absent for the mirror of
// that reason: both engines truncate a torn tail during recovery, after the
// crash, through their own handles opened by path, never through this one.
//
// *os.File satisfies this interface directly, which is what keeps the
// production path free of wrappers.
type File interface {
	io.Writer
	io.Seeker
	Sync() error
	Close() error
}

// Opener opens a file for appending. The signature is os.OpenFile's on purpose:
// callers that hold one can swap it for a fault-injecting Disk without changing
// a single call site.
type Opener func(path string, flag int, perm os.FileMode) (File, error)

// OSOpener opens a real file and returns the *os.File unwrapped. It is what
// production callers use.
func OSOpener(path string, flag int, perm os.FileMode) (File, error) {
	f, err := os.OpenFile(path, flag, perm) //nolint:gosec // path is built from a caller-provided data dir, not untrusted input
	if err != nil {
		return nil, err
	}
	return f, nil
}

// SyncDir syncs a folder, which makes the names in it durable. The folder is
// opened like every other file of the engine, so a simulated disk sees it.
func SyncDir(open Opener, dir string) error {
	d, err := open(dir, os.O_RDONLY, 0)
	if err != nil {
		return fmt.Errorf("open dir for fsync: %w", err)
	}
	defer func() { _ = d.Close() }()
	if err := d.Sync(); err != nil {
		return fmt.Errorf("fsync dir: %w", err)
	}
	return nil
}

// MakeDir makes a folder, and the ones above it that are missing, and syncs the
// folder that holds each one before anything goes in it. The name of a new folder
// can be lost with the power like the one of a new file, and all that was synced
// inside goes with it.
//
// The holder of a folder that was there is synced too, because whoever made it
// may not have done so. That is one level: the ones above are left to whoever
// made them. When the holder cannot be synced, because this user may not read it
// or its file system syncs no folders, it is left as it is.
func MakeDir(open Opener, dir string, perm os.FileMode) error {
	if _, err := os.Stat(dir); errors.Is(err, os.ErrNotExist) {
		if err := MakeDir(open, filepath.Dir(dir), perm); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(dir, perm); err != nil {
		return err
	}
	// The system finds the holder, and not the text of the path, because dir can
	// be a link.
	err := SyncDir(open, dir+string(filepath.Separator)+"..")
	if errors.Is(err, os.ErrPermission) || errors.Is(err, syscall.EINVAL) || errors.Is(err, errors.ErrUnsupported) {
		return nil
	}
	return err
}
