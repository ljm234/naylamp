//go:build !linux

package cluster

import (
	"syscall"
	"time"
)

// limitUnacked sets nothing here: the option is of Linux, where the nodes run.
// A link without acknowledgements ends when its buffer is full and a write has
// waited for the whole socket timeout.
func limitUnacked(time.Duration) func(network, address string, c syscall.RawConn) error {
	return nil
}
