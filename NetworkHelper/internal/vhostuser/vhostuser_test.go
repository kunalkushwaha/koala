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
	device  *Device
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
	f.device = NewDevice(backendConn, backendFrames)
	go func() {
		stats, err := f.device.Run()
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
	if err := ignoringEINTR(func() error { return unix.Sendmsg(f.fd, msg, oob, nil, 0) }); err != nil {
		f.t.Fatalf("send %d: %v", request, err)
	}
}

// ignoringEINTR repeats a raw syscall the Go runtime's own signals
// (preemption, SIGURG) interrupted; net.Conn reads do this themselves.
func ignoringEINTR(call func() error) error {
	for {
		if err := call(); err != unix.EINTR {
			return err
		}
	}
}

func (f *frontend) reply(request uint32) []byte {
	f.t.Helper()
	_ = unix.SetsockoptTimeval(f.fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 5})
	buf := make([]byte, 64)
	var n int
	err := ignoringEINTR(func() (err error) { n, err = unix.Read(f.fd, buf); return })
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
		f.setupQueue(q, 0)
	}
	f.sync()
}

// setupQueue sets queue q up at position base, with new eventfds, enabled.
func (f *frontend) setupQueue(q int, base uint32) {
	f.t.Helper()
	f.send(reqSetVringNum, 0, state(uint32(q), qsize))
	f.send(reqSetVringBase, 0, state(uint32(q), base))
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

// sync is a round trip: every message sent before it was handled.
func (f *frontend) sync() {
	f.t.Helper()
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
	if err := ignoringEINTR(func() error { _, err := unix.Write(f.kick[q], le64(1)); return err }); err != nil {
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
	// The call follows used.idx (the device notifies after draining), and the
	// eventfd is non-blocking (the device set it so, on the shared file).
	var calls [8]byte
	signalled := false
	for deadline := time.Now().Add(5 * time.Second); !signalled && time.Now().Before(deadline); {
		if _, err := unix.Read(f.call[txQueue], calls[:]); err == nil {
			signalled = true
		} else {
			time.Sleep(time.Millisecond)
		}
	}
	if !signalled {
		t.Fatal("tx call not signalled")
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

// transmitOne offers a header-and-frame chain in tx slot slot (descriptors
// 2*slot and 2*slot+1) and kicks.
func (f *frontend) transmitOne(slot uint16, sent []byte) {
	f.t.Helper()
	d := 2 * (slot % (qsize / 2))
	f.descriptor(txQueue, d, f.buffer(make([]byte, netHeaderSize), netHeaderSize), netHeaderSize, descNext, d+1)
	f.descriptor(txQueue, d+1, f.buffer(sent, len(sent)), uint32(len(sent)), 0, 0)
	f.offer(txQueue, slot, d)
}

// expectFrame reads one frame from the session side within 5 s.
func (f *frontend) expectFrame(want []byte) {
	f.t.Helper()
	_ = f.frames.SetReadDeadline(time.Now().Add(5 * time.Second))
	got := make([]byte, 70000)
	n, err := f.frames.Read(got)
	if err != nil || !bytes.Equal(got[:n], want) {
		f.t.Fatalf("frame on the session side: %d bytes, %v", n, err)
	}
}

// expectNoFrame checks that nothing reaches the session side for 200 ms.
func (f *frontend) expectNoFrame() {
	f.t.Helper()
	_ = f.frames.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	got := make([]byte, 70000)
	if n, err := f.frames.Read(got); err == nil {
		f.t.Fatalf("a %d-byte frame reached the session side", n)
	}
}

// receiveInto offers one 2048-byte receive buffer in rx slot slot and returns
// its guest address.
func (f *frontend) receiveInto(slot uint16) uint64 {
	rx := f.buffer(nil, 2048)
	f.descriptor(rxQueue, slot%qsize, rx, 2048, descWrite, 0)
	f.offer(rxQueue, slot, slot%qsize)
	return rx
}

func (f *frontend) vringBase(q uint32) uint32 {
	f.t.Helper()
	f.send(reqGetVringBase, 0, state(q, 0))
	r := f.reply(reqGetVringBase)
	if binary.LittleEndian.Uint32(r) != q {
		f.t.Fatalf("GET_VRING_BASE replied for queue %d", binary.LittleEndian.Uint32(r))
	}
	return binary.LittleEndian.Uint32(r[4:])
}

// L07F1 AC1: GET_VRING_BASE stops the ring before it replies, with the final
// position; buffers posted afterwards are not consumed.
func TestGetVringBaseStopsTheRingFirst(t *testing.T) {
	f := newFrontend(t)
	f.setup()
	f.transmitOne(0, frame(100))
	f.expectFrame(frame(100))
	f.waitUsed(txQueue, 1)
	if got := f.vringBase(txQueue); got != 1 {
		t.Fatalf("tx position %d, want 1", got)
	}
	f.transmitOne(1, frame(200))
	f.expectNoFrame()
	if idx, _, _ := f.used(txQueue); idx != 1 {
		t.Fatalf("tx used.idx %d after the ring stopped", idx)
	}
	if got := f.vringBase(rxQueue); got != 0 {
		t.Fatalf("rx position %d, want 0", got)
	}
	f.receiveInto(0)
	if _, err := f.frames.Write(frame(64)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if idx, _, _ := f.used(rxQueue); idx != 0 {
		t.Fatalf("rx used.idx %d after the ring stopped", idx)
	}
	_ = unix.Close(f.fd)
	if r := f.wait(); r.err != nil {
		t.Fatalf("Run: %v", r.err)
	}
}

// L07F1 AC2: a stopped ring set up again (a device reset) moves frames again,
// from the position given.
func TestAStoppedRingRestarts(t *testing.T) {
	f := newFrontend(t)
	f.setup()
	f.transmitOne(0, frame(100))
	f.expectFrame(frame(100))
	f.waitUsed(txQueue, 1)
	base := f.vringBase(txQueue)
	f.vringBase(rxQueue)
	// A running ring may not be set up again; both are stopped now.
	f.setupQueue(txQueue, base)
	f.setupQueue(rxQueue, 0)
	f.sync()
	f.transmitOne(1, frame(300))
	f.expectFrame(frame(300))
	f.waitUsed(txQueue, 2)
	rx := f.receiveInto(0)
	if _, err := f.frames.Write(frame(80)); err != nil {
		t.Fatal(err)
	}
	if _, length := f.waitUsed(rxQueue, 1); int(length) != netHeaderSize+80 {
		t.Fatalf("rx length %d", length)
	}
	if !bytes.Equal(f.mem[rx-guestBase+netHeaderSize:][:80], frame(80)) {
		t.Fatal("received frame wrong after the restart")
	}
	_ = unix.Close(f.fd)
	if r := f.wait(); r.err != nil || r.stats.TxFrames != 2 || r.stats.RxFrames != 1 {
		t.Fatalf("Run: %+v %v", r.stats, r.err)
	}
}

// L07F1 AC3: a disabled transmit ring sends nothing until enabled, then sends
// what was posted; a frame for a disabled receive ring is dropped.
func TestDisabledRingsMoveNothing(t *testing.T) {
	f := newFrontend(t)
	f.setup()
	f.send(reqSetVringEnable, 0, state(txQueue, 0))
	f.send(reqSetVringEnable, 0, state(rxQueue, 0))
	f.sync()
	f.transmitOne(0, frame(120))
	f.expectNoFrame()
	if idx, _, _ := f.used(txQueue); idx != 0 {
		t.Fatalf("tx used.idx %d while disabled", idx)
	}
	f.send(reqSetVringEnable, 0, state(txQueue, 1))
	f.expectFrame(frame(120))
	f.receiveInto(0)
	if _, err := f.frames.Write(frame(90)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if idx, _, _ := f.used(rxQueue); idx != 0 {
		t.Fatalf("rx used.idx %d while disabled", idx)
	}
	_ = unix.Close(f.fd)
	if r := f.wait(); r.err != nil || r.stats.RxDropped != 1 || r.stats.TxFrames != 1 {
		t.Fatalf("Run: %+v %v", r.stats, r.err)
	}
}

// L07F1 AC4: the session's end of the frames socket closing leaves the device
// running (transmitted frames complete and are dropped); a replacement
// restores frames both ways.
func TestTheDeviceOutlivesItsFramesSocket(t *testing.T) {
	f := newFrontend(t)
	f.setup()
	_ = f.frames.Close() // koala-net's session ended
	f.transmitOne(0, frame(100))
	f.waitUsed(txQueue, 1) // completed to the guest
	f.transmitOne(1, frame(110))
	f.waitUsed(txQueue, 2)

	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	f.device.ReplaceFrames(unixConn(t, pair[0]))
	f.frames = unixConn(t, pair[1])
	f.transmitOne(2, frame(130))
	f.expectFrame(frame(130))
	rx := f.receiveInto(0)
	if _, err := f.frames.Write(frame(70)); err != nil {
		t.Fatal(err)
	}
	if _, length := f.waitUsed(rxQueue, 1); int(length) != netHeaderSize+70 {
		t.Fatalf("rx length %d", length)
	}
	if !bytes.Equal(f.mem[rx-guestBase+netHeaderSize:][:70], frame(70)) {
		t.Fatal("received frame wrong after the replacement")
	}
	_ = unix.Close(f.fd)
	r := f.wait()
	if r.err != nil || r.stats.TxDropped < 1 || r.stats.TxFrames != 1 || r.stats.RxFrames != 1 {
		t.Fatalf("Run: %+v %v", r.stats, r.err)
	}
}

// L19: the device offers no virtio-net offload, and refuses one asked for,
// so every frame the guest sends is whole and checksummed before koala-net
// reads it (the reason a guest can't reach the host's offload paths, as in
// the 2026 Firecracker virtio-net escape). The offered set is pinned by its
// bits, not by the constant, so widening the constant fails here too.
func TestNoOffloadIsOfferedOrAccepted(t *testing.T) {
	const mac, protocol, version1 = 1 << 5, 1 << 30, 1 << 32
	offloads := []struct {
		name string
		bit  uint
	}{
		{"CSUM", 0}, {"GUEST_CSUM", 1}, {"GUEST_TSO4", 7}, {"GUEST_TSO6", 8}, {"GUEST_ECN", 9},
		{"GUEST_UFO", 10}, {"HOST_TSO4", 11}, {"HOST_TSO6", 12}, {"HOST_ECN", 13}, {"HOST_UFO", 14},
		{"GUEST_USO4", 54}, {"GUEST_USO6", 55}, {"HOST_USO", 56},
	}
	f := newFrontend(t)
	f.send(reqGetFeatures, 0, nil)
	got := binary.LittleEndian.Uint64(f.reply(reqGetFeatures))
	if got != mac|protocol|version1 {
		t.Fatalf("offered features %#x, want exactly MAC|PROTOCOL_FEATURES|VERSION_1 (%#x)", got, uint64(mac|protocol|version1))
	}
	for _, o := range offloads {
		if got&(1<<o.bit) != 0 {
			t.Errorf("VIRTIO_NET_F_%s (bit %d) is offered", o.name, o.bit)
		}
	}
	for _, o := range offloads {
		t.Run(o.name, func(t *testing.T) {
			f := newFrontend(t)
			f.send(reqSetFeatures, 0, le64(version1|1<<o.bit))
			if r := f.wait(); r.err == nil || !strings.Contains(r.err.Error(), "not offered") {
				t.Fatalf("SET_FEATURES with VIRTIO_NET_F_%s: Serve returned %v, want a refusal", o.name, r.err)
			}
		})
	}
}
