//go:build linux || darwin

package cluster

import "syscall"

// mayOpen returns how many files this process may have open. The runtime of Go has
// raised the limit as far as it goes by the time that this is asked.
func mayOpen() uint64 {
	var limit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil {
		return maxGuests + ownFiles
	}
	return limit.Cur
}
