package drive

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"syscall"
)

// This file is the other end of FUSE, as include/uapi/linux/fuse.h describes
// it, for a file system that is one file. The kernel writes a request and takes
// its answer, one after another, so the order of the log is the one in which
// the device got them.

// The requests that a file of its own can get. The kernel does without the
// answer to any other.
const (
	opForget      = 2
	opGetattr     = 3
	opSetattr     = 4
	opOpen        = 14
	opRead        = 15
	opWrite       = 16
	opStatfs      = 17
	opRelease     = 18
	opFsync       = 20
	opFlush       = 25
	opInit        = 26
	opInterrupt   = 36
	opDestroy     = 38
	opBatchForget = 42
)

const (
	headerSize = 40      // what comes before each request
	maxWrite   = 1 << 20 // the longest write that the kernel may ask for
	pageSize   = 4096    // and what it is counted in

	flagBigWrites = 1 << 5 // writes of more than a page
	flagMaxPages  = 1 << 22
	openDirect    = 1 // the kernel keeps no copy of the file, so no write waits there
)

// serve mounts the file and answers the kernel until it is unmounted.
func (d *Drive) serve() error {
	fd, err := syscall.Open("/dev/fuse", syscall.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("open /dev/fuse: %w", err)
	}
	// The root of this file system is not a folder but the file.
	options := fmt.Sprintf("fd=%d,rootmode=%o,user_id=%d,group_id=%d", fd, syscall.S_IFREG|0o600, os.Getuid(), os.Getgid())
	if err := syscall.Mount("drive", d.file, "fuse", syscall.MS_NOSUID|syscall.MS_NODEV, options); err != nil {
		return errors.Join(fmt.Errorf("mount the file: %w", err), syscall.Close(fd))
	}
	d.kernel = fd
	go func() { d.served <- errors.Join(d.answer(), syscall.Close(fd)) }()
	return nil
}

func (d *Drive) answer() error {
	request := make([]byte, maxWrite+pageSize)
	for {
		n, err := syscall.Read(d.kernel, request)
		switch {
		case errors.Is(err, syscall.ENODEV):
			return nil // it was unmounted
		case errors.Is(err, syscall.EINTR), errors.Is(err, syscall.EAGAIN), errors.Is(err, syscall.ENOENT):
			continue
		case err != nil:
			return fmt.Errorf("read a request: %w", err)
		case n < headerSize:
			return fmt.Errorf("a request of %d bytes", n)
		}
		op, unique := binary.LittleEndian.Uint32(request[4:]), request[8:16]
		if op == opForget || op == opBatchForget || op == opInterrupt {
			continue // they have no answer
		}
		body, errno := d.do(op, request[headerSize:n])
		answer := make([]byte, 16, 16+len(body))
		binary.LittleEndian.PutUint32(answer, uint32(16+len(body)))      //nolint:gosec // a megabyte at most
		binary.LittleEndian.PutUint32(answer[4:], uint32(-int32(errno))) //nolint:gosec // the kernel takes the error below zero
		copy(answer[8:], unique)
		if _, err := syscall.Write(d.kernel, append(answer, body...)); err != nil && !errors.Is(err, syscall.ENOENT) {
			return fmt.Errorf("answer request %d: %w", op, err)
		}
	}
}

// do runs one request, and returns the body of its answer.
func (d *Drive) do(op uint32, in []byte) ([]byte, syscall.Errno) {
	u32, u64 := func(at int) uint32 { return binary.LittleEndian.Uint32(in[at:]) }, func(at int) uint64 { return binary.LittleEndian.Uint64(in[at:]) }
	switch op {
	case opInit:
		out := make([]byte, 64)
		for at, v := range map[int]uint32{0: 7, 4: 31, 8: u32(8), 12: u32(12) & (flagBigWrites | flagMaxPages), 20: maxWrite, 24: 1, 28: maxWrite / pageSize} {
			binary.LittleEndian.PutUint32(out[at:], v)
		}
		return out, 0
	case opGetattr, opSetattr:
		out := make([]byte, 104)
		for at, v := range map[int]uint64{16: 1, 24: uint64(d.size), 32: uint64(d.size) / 512} { //nolint:gosec // a size is not below zero
			binary.LittleEndian.PutUint64(out[at:], v)
		}
		for at, v := range map[int]uint32{76: syscall.S_IFREG | 0o600, 80: 1, 96: pageSize} {
			binary.LittleEndian.PutUint32(out[at:], v)
		}
		return out, 0
	case opOpen:
		out := make([]byte, 16)
		binary.LittleEndian.PutUint32(out[8:], openDirect)
		return out, 0
	case opRead:
		at, size := int64(u64(8)), int64(u32(16)) //nolint:gosec // both are inside the file
		out := make([]byte, max(0, min(size, d.size-at)))
		d.mu.Lock()
		defer d.mu.Unlock()
		d.now.read(out, at)
		return out, 0
	case opWrite:
		at, size := int64(u64(8)), int(u32(16)) //nolint:gosec // both are inside the file
		e := event{drive: d, at: at, size: size}
		if data := in[40 : 40+size]; bytes.Count(data, []byte{0}) < size {
			e.data = bytes.Clone(data)
		}
		d.mu.Lock()
		d.now.write(e.data, size, at)
		d.mu.Unlock()
		d.log.add(e)
		out := make([]byte, 8)
		binary.LittleEndian.PutUint32(out, uint32(size)) //nolint:gosec // as it came
		return out, 0
	case opFsync:
		d.log.add(event{drive: d})
		return nil, 0
	case opFlush, opRelease, opDestroy:
		return nil, 0
	case opStatfs:
		return make([]byte, 80), 0
	default:
		return nil, syscall.ENOSYS
	}
}
