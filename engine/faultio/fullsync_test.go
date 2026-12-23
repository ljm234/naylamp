package faultio

import (
	"os"
	"path/filepath"
	"testing"
)

// These tests check three things: that fullSyncFile.Sync goes to FullSync and
// not to the Sync of the embedded file, that the default mode does not pay for
// the strong barrier, and that a Disk in SyncFull mode does.
//
// They do not check that FullSync issues the fcntl. The counter they read is
// incremented by FullSync itself, whatever its body does.
// fullsync_darwin_test.go checks that, by the type of the error. And nothing
// that runs on the machine can check that the drive committed the bytes to the
// physical medium, which needs a power cut and an observer outside.
//
// None of the three can use t.Parallel. They read a counter of the whole
// process before and after and assert the exact difference, which another test
// issuing a barrier at the same moment would change.

// TestFullSync_TakesTheStrongBranch pins the dispatch: degrade fullSyncFile.Sync
// to call the embedded file's Sync and the count stops moving. It says nothing
// about what FullSync does once it is reached.
func TestFullSync_TakesTheStrongBranch(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "barrier")

	before := FullSyncCount()

	open := OSOpenerMode(SyncFull)
	f, err := open(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := f.Write([]byte("bytes that want to reach the medium")); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := f.Sync(); err != nil {
		t.Fatalf("full sync on a real file: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	if got := FullSyncCount(); got != before+1 {
		t.Fatalf("full sync count went %d -> %d: the strong branch was not taken", before, got)
	}
}

// TestFullSync_DefaultModeStaysOnFsync is the other half: asking for the
// default must not quietly pay for the strong barrier, and OSOpenerMode must
// hand back the plain opener rather than a wrapper.
func TestFullSync_DefaultModeStaysOnFsync(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "plain")

	before := FullSyncCount()

	f, err := OSOpenerMode(SyncFsync)(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := f.Write([]byte("ordinary bytes")); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	if got := FullSyncCount(); got != before {
		t.Fatalf("full sync count moved %d -> %d under SyncFsync", before, got)
	}
	// The production path is the *os.File itself, with no wrapper in the way,
	// so the seam costs one interface dispatch. The test asks what the value is
	// and not what it is not, so that a new wrapper is caught as well.
	if _, plain := f.(*os.File); !plain {
		t.Fatalf("SyncFsync handed back %T, not the *os.File itself", f)
	}
}

// TestFullSync_DiskUsesTheModeItWasGiven keeps the injector honest: a Disk in
// SyncFull mode has to pay for the strong barrier too, otherwise a durability
// run under that mode would be measuring the weak one.
func TestFullSync_DiskUsesTheModeItWasGiven(t *testing.T) {
	dir := t.TempDir()
	d := NewDisk(SyncFull)

	before := FullSyncCount()
	f, err := d.Opener()(filepath.Join(dir, "log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := f.Write([]byte("x")); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := f.Sync(); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if got := FullSyncCount(); got != before+1 {
		t.Fatalf("full sync count went %d -> %d: the Disk ignored SyncFull", before, got)
	}
}

// TestFullSync_SupportIsReportedNotAssumed records what this platform actually
// offers, so a run's log says which barrier the numbers were measured against
// instead of leaving it to be inferred from the operating system.
func TestFullSync_SupportIsReportedNotAssumed(t *testing.T) {
	if FullSyncSupported {
		t.Log("this platform issues F_FULLFSYNC: Sync asks the drive to flush its own cache")
	} else {
		t.Log("this platform has no stronger barrier than fsync(2): FullSync degrades and says so")
	}
}
