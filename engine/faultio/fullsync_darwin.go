//go:build darwin

package faultio

import (
	"fmt"
	"os"
	"syscall"
)

// FullSyncSupported reports whether FullSync issues a barrier stronger than
// fsync(2) on this platform. It is true here.
const FullSyncSupported = true

// FullSync asks the drive to flush its own write cache to the physical medium.
// On macOS, fsync(2) hands the bytes to the drive and returns, and the drive is
// free to hold them in a volatile cache it will lose on a power cut.
// F_FULLFSYNC is Apple's documented way to ask for that flush.
//
// It goes through the standard library because the module has no external
// dependencies, and one fcntl does not justify golang.org/x/sys. SyscallConn is
// how you reach a descriptor without racing the runtime's own use of it.
func FullSync(f *os.File) error {
	sc, err := f.SyscallConn()
	if err != nil {
		return fmt.Errorf("faultio: syscall conn for full sync: %w", err)
	}
	var errno syscall.Errno
	if cerr := sc.Control(func(fd uintptr) {
		_, _, errno = syscall.Syscall(syscall.SYS_FCNTL, fd, uintptr(syscall.F_FULLFSYNC), 0)
	}); cerr != nil {
		return fmt.Errorf("faultio: full sync control: %w", cerr)
	}
	if errno != 0 {
		return fmt.Errorf("faultio: F_FULLFSYNC: %w", errno)
	}
	fullSyncs.Add(1)
	return nil
}
