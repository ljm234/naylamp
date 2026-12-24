//go:build darwin

package faultio

import (
	"errors"
	"os"
	"syscall"
	"testing"
)

// These two tests check, from inside the process, that FullSync issues the
// fcntl and does not fall back to fsync(2). They cannot check that the drive
// flushed its cache to the medium: both calls return zero on a healthy regular
// file and leave no trace.
//
// They run only on darwin, and CI runs on Linux, so CI never executes them.
// After a change to fullsync_darwin.go they have to be run by hand on a Mac.

// TestFullSync_DoesNotRouteThroughFileSync catches the degradation that matters,
// and it catches it by type rather than by errno.
//
// On a device that supports neither barrier, both calls fail with the same
// errno. They do not fail with the same Go error: os.File.Sync wraps its errno
// in an *os.PathError with the file's name in it, and the fcntl path wraps it in
// an error of its own. So an implementation that quietly became f.Sync() is
// visible here even though the operating system saw an equivalent failure.
//
// What this does not establish: that the command reached the drive. It
// establishes that the call did not go through os.File.Sync.
func TestFullSync_DoesNotRouteThroughFileSync(t *testing.T) {
	f, err := os.OpenFile(os.DevNull, os.O_RDWR, 0)
	if err != nil {
		t.Fatalf("open %s: %v", os.DevNull, err)
	}
	defer func() { _ = f.Close() }()

	// The premise the discrimination rests on: this device refuses both
	// barriers. If some future platform starts accepting them, the check below
	// can no longer tell the two apart, and this test fails until it has another
	// device to ask.
	var pathErr *os.PathError
	if serr := f.Sync(); !errors.As(serr, &pathErr) {
		t.Fatalf("%s accepted fsync(2) (%v), so it can no longer tell the two paths apart", os.DevNull, serr)
	}

	ferr := FullSync(f)
	if ferr == nil {
		t.Fatalf("%s refused fsync(2) but accepted the full barrier, which no single implementation can do", os.DevNull)
	}
	if errors.As(ferr, &pathErr) {
		t.Fatalf("the full barrier returned %T: it routed through os.File.Sync instead of issuing the fcntl", ferr)
	}
	var errno syscall.Errno
	if !errors.As(ferr, &errno) {
		t.Fatalf("the full barrier returned %T (%v), want one that wraps the syscall.Errno of the fcntl", ferr, ferr)
	}
}

// TestFullSync_UsesACommandARegularFileAccepts pins the command number. Every
// neighbouring fcntl constant tried against a regular file (50, 52, 37, 99)
// comes back with an errno; F_FULLFSYNC comes back clean. So a typo in the
// constant shows up here, which the type check above would miss because a wrong
// command also returns an errno.
//
// The pair is the whole guard, and the pair still stops short of the medium.
func TestFullSync_UsesACommandARegularFileAccepts(t *testing.T) {
	f, err := os.CreateTemp(t.TempDir(), "barrier")
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	defer func() { _ = f.Close() }()
	if _, werr := f.Write([]byte("bytes for the barrier to carry")); werr != nil {
		t.Fatalf("write: %v", werr)
	}
	if ferr := FullSync(f); ferr != nil {
		t.Fatalf("the full barrier failed on a plain regular file: %v", ferr)
	}
}
