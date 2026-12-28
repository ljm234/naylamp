package cluster

import (
	"syscall"
	"time"
)

// tcpUserTimeout is TCP_USER_TIMEOUT of linux/tcp.h, which package syscall does
// not have for every processor.
const tcpUserTimeout = 0x12

// limitUnacked is the Control of a dialer whose connections end when what was
// sent on them has gone without an acknowledgement for d. The kernel ends them,
// and a Read or a Write that waits on one returns.
func limitUnacked(d time.Duration) func(network, address string, c syscall.RawConn) error {
	return func(_, _ string, c syscall.RawConn) error {
		var err error
		if cerr := c.Control(func(fd uintptr) {
			err = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, tcpUserTimeout, int(d.Milliseconds()))
		}); cerr != nil {
			return cerr
		}
		return err
	}
}
