//go:build !linux && !darwin

package cluster

// mayOpen returns how many files this process may have open, which is not asked
// here.
func mayOpen() uint64 { return maxGuests + ownFiles }
