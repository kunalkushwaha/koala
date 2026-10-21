//go:build linux

package vhostuser

import (
	"bytes"
	"encoding/binary"
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// A fake frontend: what Cloud Hypervisor does over the socket, with a memfd
// as guest memory and real eventfds.
const (
	memSize   = 1 << 20
	guestBase = 0x10000000
	userBase  = 0x7f0000000000
	qsize     = 8
)

// Ring layout (offsets into guest memory), per queue: desc, avail, used.
var ringOffsets = [2][3]uint64{{0x0000, 0x1000, 0x2000}, {0x3000, 0x4000, 0x5000}}

type frontend struct {
	t       *testing.T
	fd      int
	mem     []byte
	kick    [2]int
	call    [2]int
	frames  *net.UnixConn // the test's end of the frames socket
	done    chan result
	nextBuf uint64
}

type result struct {
	stats Stats
	err   error
}

func newFrontend(t *testing.T) *frontend {
	t.Helper()
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	backendConn := unixConn(t, pair[1])
	framePair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	backendFrames := unixConn(t, framePair[0])
	f := &frontend{t: t, fd: pair[0], frames: unixConn(t, framePair[1]), done: make(chan result, 1), nextBuf: 0x10000}
	go func() {
		stats, err := Serve(backendConn, backendFrames)
		f.done <- result{stats, err}
	}()
	t.Cleanup(func() { _ = unix.Close(f.fd); _ = f.frames.Close() })
	return f
}

func unixConn(t *testing.T, fd int) *net.UnixConn {
	t.Helper()
	file := os.NewFile(uintptr(fd), "socket")
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		t.Fatal(err)
	}
	return conn.(*net.UnixConn)
}

func (f *frontend) send(request uint32, flags uint32, payload []byte, fds ...int) {
	f.t.Helper()
	msg := make([]byte, headerSize+len(payload))
	binary.LittleEndian.PutUint32(msg, request)
	binary.LittleEndian.PutUint32(msg[4:], flagVersion|flags)
	binary.LittleEndian.PutUint32(msg[8:], uint32(len(payload)))
	copy(msg[headerSize:], payload)
	var oob []byte
	if len(fds) > 0 {
		oob = unix.UnixRights(fds...)
	}
	if err := unix.Sendmsg(f.fd, msg, oob, nil, 0); err != nil {
		f.t.Fatalf("send %d: %v", request, err)
	}
}

func (f *frontend) reply(request uint32) []byte {
	f.t.Helper()
	_ = unix.SetsockoptTimeval(f.fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 5})
	buf := make([]byte, 64)
	n, err := unix.Read(f.fd, buf)
	if err != nil || n < headerSize {
		f.t.Fatalf("reply to %d: %d bytes, %v", request, n, err)
	}
	if got := binary.LittleEndian.Uint32(buf); got != request || binary.LittleEndian.Uint32(buf[4:])&flagReply == 0 {
		f.t.Fatalf("reply: request %d flags %#x", got, binary.LittleEndian.Uint32(buf[4:]))
	}
	return buf[headerSize:n]
}

func le64(v uint64) []byte { b := make([]byte, 8); binary.LittleEndian.PutUint64(b, v); return b }
func state(index, num uint32) []byte {
	b := make([]byte, 8)
	binary.LittleEndian.PutUint32(b, index)
	binary.LittleEndian.PutUint32(b[4:], num)
	return b
}

func eventfd(t *testing.T) int {
	fd, err := unix.Eventfd(0, unix.EFD_CLOEXEC)
	if err != nil {
		t.Fatal(err)
	}
	return fd
}

// setup negotiates, shares memory and starts both queues.
func (f *frontend) setup() {
	f.t.Helper()
	f.send(reqGetFeatures, 0, nil)
	if got := binary.LittleEndian.Uint64(f.reply(reqGetFeatures)); got&featureVersion1 == 0 {
		f.t.Fatalf("features %#x lack VERSION_1", got)
	}
	f.send(reqSetFeatures, 0, le64(featureVersion1|featureProtocolFeatures))
	f.send(reqGetProtocolFeatures, 0, nil)
	f.reply(reqGetProtocolFeatures)
	f.send(reqSetProtocolFeatures, 0, le64(protocolReplyAck))
	f.send(reqSetOwner, flagNeedReply, nil)
	if ack := f.reply(reqSetOwner); binary.LittleEndian.Uint64(ack) != 0 {
		f.t.Fatalf("SET_OWNER ack %v", ack)
	}

	memfd, err := unix.MemfdCreate("guest", unix.MFD_CLOEXEC)
	if err != nil {
		f.t.Fatal(err)
	}
	if err := unix.Ftruncate(memfd, memSize); err != nil {
		f.t.Fatal(err)
	}
	f.mem, err = unix.Mmap(memfd, 0, memSize, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		f.t.Fatal(err)
	}
	table := make([]byte, 8+32)
	binary.LittleEndian.PutUint32(table, 1)
	binary.LittleEndian.PutUint64(table[8:], guestBase)
	binary.LittleEndian.PutUint64(table[16:], memSize)
	binary.LittleEndian.PutUint64(table[24:], userBase)
	f.send(reqSetMemTable, 0, table, memfd)
	_ = unix.Close(memfd)

	for q := 0; q < 2; q++ {
		f.send(reqSetVringNum, 0, state(uint32(q), qsize))
		f.send(reqSetVringBase, 0, state(uint32(q), 0))
		addr := make([]byte, 40)
		binary.LittleEndian.PutUint32(addr, uint32(q))
		binary.LittleEndian.PutUint64(addr[8:], userBase+ringOffsets[q][0])
		binary.LittleEndian.PutUint64(addr[16:], userBase+ringOffsets[q][2])
		binary.LittleEndian.PutUint64(addr[24:], userBase+ringOffsets[q][1])
		f.send(reqSetVringAddr, 0, addr)
		f.call[q], f.kick[q] = eventfd(f.t), eventfd(f.t)
		f.send(reqSetVringCall, 0, le64(uint64(q)), f.call[q])
		f.send(reqSetVringKick, 0, le64(uint64(q)), f.kick[q])
		f.send(reqSetVringEnable, 0, state(uint32(q), 1))
	}
	// A round trip proves every message above was accepted.
	f.send(reqGetFeatures, 0, nil)
	f.reply(reqGetFeatures)
}

// buffer places data in guest memory and returns its guest address.
func (f *frontend) buffer(data []byte, size int) uint64 {
	offset := f.nextBuf
	f.nextBuf += uint64(size+15) &^ 15
	copy(f.mem[offset:], data)
	return guestBase + offset
}

func (f *frontend) descriptor(q int, i uint16, addr uint64, length uint32, flags, next uint16) {
	d := f.mem[ringOffsets[q][0]+16*uint64(i):]
	binary.LittleEndian.PutUint64(d, addr)
	binary.LittleEndian.PutUint32(d[8:], length)
	binary.LittleEndian.PutUint16(d[12:], flags)
	binary.LittleEndian.PutUint16(d[14:], next)
}

// offer makes head available on queue q and kicks.
func (f *frontend) offer(q int, slot uint16, head uint16) {
	avail := f.mem[ringOffsets[q][1]:]
	binary.LittleEndian.PutUint16(avail[4+2*int(slot%qsize):], head)
	binary.LittleEndian.PutUint16(avail[2:], slot+1)
	if _, err := unix.Write(f.kick[q], le64(1)); err != nil {
		f.t.Fatal(err)
	}
}

func (f *frontend) used(q int) (idx uint16, id, length uint32) {
	u := f.mem[ringOffsets[q][2]:]
	idx = binary.LittleEndian.Uint16(u[2:])
	if idx > 0 {
		e := u[4+8*int((idx-1)%qsize):]
		id, length = binary.LittleEndian.Uint32(e), binary.LittleEndian.Uint32(e[4:])
	}
	return
}

func (f *frontend) waitUsed(q int, want uint16) (uint32, uint32) {
	f.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if idx, id, length := f.used(q); idx == want {
			return id, length
		}
		time.Sleep(time.Millisecond)
	}
	f.t.Fatalf("queue %d: used.idx never reached %d", q, want)
	return 0, 0
}

func (f *frontend) wait() result {
	f.t.Helper()
	select {
	case r := <-f.done:
		return r
	case <-time.After(5 * time.Second):
		f.t.Fatal("Serve did not return")
		return result{}
	}
}

func frame(size int) []byte {
	b := make([]byte, size)
	for i := range b {
		b[i] = byte(i*7 + 3)
	}
	return b
}

func TestFramesMoveBothWays(t *testing.T) {
	f := newFrontend(t)
	f.setup()

	// Transmit: a header descriptor chained to the frame.
	sent := frame(1514)
	f.descriptor(txQueue, 0, f.buffer(make([]byte, netHeaderSize), netHeaderSize), netHeaderSize, descNext, 1)
	f.descriptor(txQueue, 1, f.buffer(sent, len(sent)), uint32(len(sent)), 0, 0)
	f.offer(txQueue, 0, 0)
	_ = f.frames.SetReadDeadline(time.Now().Add(5 * time.Second))
	got := make([]byte, 70000)
	n, err := f.frames.Read(got)
	if err != nil || !bytes.Equal(got[:n], sent) {
		t.Fatalf("transmitted frame: %d bytes, %v", n, err)
	}
	if id, _ := f.waitUsed(txQueue, 1); id != 0 {
		t.Fatalf("tx used id %d", id)
	}
	var calls [8]byte
	if _, err := unix.Read(f.call[txQueue], calls[:]); err != nil {
		t.Fatalf("tx call not signalled: %v", err)
	}

	// Receive: one writable buffer, then a frame from the session side.
	rx := f.buffer(nil, 2048)
	f.descriptor(rxQueue, 0, rx, 2048, descWrite, 0)
	f.offer(rxQueue, 0, 0)
	incoming := frame(600)
	if _, err := f.frames.Write(incoming); err != nil {
		t.Fatal(err)
	}
	_, length := f.waitUsed(rxQueue, 1)
	if int(length) != netHeaderSize+len(incoming) {
		t.Fatalf("rx used length %d", length)
	}
	data := f.mem[rx-guestBase:]
	if binary.LittleEndian.Uint16(data[10:]) != 1 || !bytes.Equal(data[netHeaderSize:netHeaderSize+len(incoming)], incoming) {
		t.Fatal("received frame or header wrong in guest memory")
	}

	_ = unix.Close(f.fd) // the frontend disconnects
	r := f.wait()
	if r.err != nil || r.stats.TxFrames != 1 || r.stats.RxFrames != 1 {
		t.Fatalf("Serve: %+v %v", r.stats, r.err)
	}
}

func TestReceiveWithoutBuffersDropsTheFrame(t *testing.T) {
	f := newFrontend(t)
	f.setup()
	if _, err := f.frames.Write(frame(100)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	if idx, _, _ := f.used(rxQueue); idx != 0 {
		t.Fatalf("used.idx %d with no buffers", idx)
	}
	_ = unix.Close(f.fd)
	if r := f.wait(); r.err != nil || r.stats.RxDropped != 1 || r.stats.RxFrames != 0 {
		t.Fatalf("Serve: %+v %v", r.stats, r.err)
	}
}

// Each hostile input ends the session with an error, and nothing reaches the frames socket.
func TestHostileInputEndsTheSession(t *testing.T) {
	cases := []struct {
		name, want string
		act        func(f *frontend)
	}{
		{"descriptor outside guest memory", "outside guest memory", func(f *frontend) {
			f.descriptor(txQueue, 0, guestBase+memSize-8, 64, 0, 0)
			f.offer(txQueue, 0, 0)
		}},
		{"descriptor chain loop", "loops", func(f *frontend) {
			f.descriptor(txQueue, 0, f.buffer(nil, 64), 64, descNext, 0)
			f.offer(txQueue, 0, 0)
		}},
		{"oversized frame", "exceeds", func(f *frontend) {
			for i := uint16(0); i < qsize; i++ {
				f.descriptor(txQueue, i, f.buffer(nil, 16384), 16384, descNext, (i+1)%qsize)
			}
			f.descriptor(txQueue, qsize-1, f.buffer(nil, 16384), 16384, 0, 0)
			f.offer(txQueue, 0, 0)
		}},
		{"writable descriptor on transmit", "wrong queue", func(f *frontend) {
			f.descriptor(txQueue, 0, f.buffer(nil, 64), 64, descWrite, 0)
			f.offer(txQueue, 0, 0)
		}},
		{"head out of range", "out of range", func(f *frontend) {
			f.offer(txQueue, 0, qsize+3)
		}},
		{"unknown request", "unsupported", func(f *frontend) {
			f.send(99, 0, nil)
		}},
		{"descriptors on a message that takes none", "unexpected descriptors", func(f *frontend) {
			f.send(reqSetOwner, 0, nil, eventfd(f.t))
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := newFrontend(t)
			f.setup()
			c.act(f)
			r := f.wait()
			if r.err == nil || !strings.Contains(r.err.Error(), c.want) {
				t.Fatalf("Serve returned %v, want an error containing %q", r.err, c.want)
			}
			if r.stats.TxFrames != 0 {
				t.Fatalf("a frame left the backend: %+v", r.stats)
			}
		})
	}
}

func TestMemoryTableIsCheckedBeforeUse(t *testing.T) {
	f := newFrontend(t)
	f.send(reqSetFeatures, 0, le64(featureVersion1))
	table := make([]byte, 8+32)
	binary.LittleEndian.PutUint32(table, 2) // claims two regions, sends one descriptor
	memfd, _ := unix.MemfdCreate("guest", unix.MFD_CLOEXEC)
	f.send(reqSetMemTable, 0, table, memfd)
	_ = unix.Close(memfd)
	if r := f.wait(); r.err == nil || !strings.Contains(r.err.Error(), "memory table") {
		t.Fatalf("Serve returned %v", r.err)
	}
}
