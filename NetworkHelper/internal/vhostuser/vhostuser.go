//go:build linux

// Package vhostuser is a vhost-user-net backend (L03A, ADR 0006 option A): a
// hypervisor's vhost-user frontend (Cloud Hypervisor) connects over a Unix
// socket and shares guest memory; the backend moves Ethernet frames between
// the device's two split virtqueues and a connected SOCK_DGRAM socket, one
// frame per datagram, which koala-net's unchanged session reads.
//
// The guest is hostile. Every address the guest or the frontend supplies is
// translated through the regions of SET_MEM_TABLE and bounds-checked; a
// malformed descriptor chain, an oversized frame or an unexpected message
// ends the session instead of being repaired.
package vhostuser

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Protocol requests (vhost-user specification).
const (
	reqGetFeatures         = 1
	reqSetFeatures         = 2
	reqSetOwner            = 3
	reqResetOwner          = 4
	reqSetMemTable         = 5
	reqSetVringNum         = 8
	reqSetVringAddr        = 9
	reqSetVringBase        = 10
	reqGetVringBase        = 11
	reqSetVringKick        = 12
	reqSetVringCall        = 13
	reqSetVringErr         = 14
	reqGetProtocolFeatures = 15
	reqSetProtocolFeatures = 16
	reqSetVringEnable      = 18

	flagVersion   = 0x1
	flagReply     = 0x4
	flagNeedReply = 0x8

	headerSize   = 12
	maxPayload   = 8 + 8*32 // SET_MEM_TABLE with 8 regions is the largest message handled
	maxRegions   = 8
	vringNoFD    = 1 << 8
	maxQueueSize = 32768
)

// Features. Only these are offered: no offloads, so every frame is complete
// and checksummed, as with VZ's file-handle NIC.
const (
	featureMAC              = 1 << 5  // VIRTIO_NET_F_MAC (config space is the frontend's)
	featureProtocolFeatures = 1 << 30 // VHOST_USER_F_PROTOCOL_FEATURES
	featureVersion1         = 1 << 32 // VIRTIO_F_VERSION_1
	offeredFeatures         = featureMAC | featureProtocolFeatures | featureVersion1

	protocolReplyAck       = 1 << 3 // VHOST_USER_PROTOCOL_F_REPLY_ACK
	offeredProtocolFeature = protocolReplyAck
)

// Descriptor flags.
const (
	descNext     = 1
	descWrite    = 2
	descIndirect = 4
)

const (
	netHeaderSize = 12 // struct virtio_net_hdr_v1 (VERSION_1 always has num_buffers)
	// MaxFrame is the largest Ethernet frame moved in either direction.
	MaxFrame = 65535
	rxQueue  = 0
	txQueue  = 1
)

// aLongTimeAgo, as a deadline, unblocks a pending read at once.
var aLongTimeAgo = time.Unix(1, 0)

// Stats counts what the backend did; read it after Serve returns.
type Stats struct {
	TxFrames, RxFrames, RxDropped uint64
}

type region struct {
	guestAddr, size, userAddr uint64
	mapping                   []byte // mapping[offset:] is the region's first byte
	offset                    uint64
}

type queue struct {
	size                uint16
	desc, avail, used   []byte
	lastAvail, usedIdx  uint16
	kick                *os.File
	call                atomic.Pointer[os.File] // replaceable while the loops run
	ready, enabled      bool
	descAddr, availAddr uint64
	usedAddr            uint64
}

type backend struct {
	conn     *net.UnixConn
	frames   *net.UnixConn
	mu       sync.Mutex // guards regions, queues and features against the message loop
	regions  []region
	queues   [2]queue
	features uint64
	protocol uint64
	started  bool
	done     chan struct{}
	failOnce sync.Once
	failure  error
	wg       sync.WaitGroup
	stats    Stats
}

// Serve runs the device for one frontend connection until the frontend
// disconnects, the frames socket fails, or the guest or frontend violates the
// protocol. It returns nil only on a clean frontend disconnect.
func Serve(conn *net.UnixConn, frames *net.UnixConn) (Stats, error) {
	b := &backend{conn: conn, frames: frames, done: make(chan struct{})}
	err := b.messageLoop()
	b.fail(err)
	b.wg.Wait()
	b.release()
	if errors.Is(b.failure, io.EOF) {
		return b.snapshot(), nil
	}
	return b.snapshot(), b.failure
}

func (b *backend) snapshot() Stats {
	return Stats{TxFrames: atomic.LoadUint64(&b.stats.TxFrames), RxFrames: atomic.LoadUint64(&b.stats.RxFrames),
		RxDropped: atomic.LoadUint64(&b.stats.RxDropped)}
}

func (b *backend) fail(err error) {
	b.failOnce.Do(func() {
		b.failure = err
		close(b.done)
		_ = b.conn.SetReadDeadline(aLongTimeAgo)
		_ = b.frames.SetReadDeadline(aLongTimeAgo)
		b.mu.Lock()
		for i := range b.queues {
			if b.queues[i].kick != nil {
				_ = b.queues[i].kick.Close() // unblocks the transmit loop
			}
		}
		b.mu.Unlock()
	})
}

func (b *backend) release() {
	for i := range b.queues {
		if call := b.queues[i].call.Swap(nil); call != nil {
			_ = call.Close()
		}
	}
	for _, r := range b.regions {
		_ = unix.Munmap(r.mapping)
	}
	b.regions = nil
}

// MARK: messages

func (b *backend) messageLoop() error {
	buf := make([]byte, headerSize+maxPayload)
	oob := make([]byte, unix.CmsgSpace(4*maxRegions))
	for {
		n, oobn, _, _, err := b.conn.ReadMsgUnix(buf[:headerSize], oob)
		if err != nil || n == 0 {
			if err == nil {
				err = io.EOF
			}
			return err
		}
		fds, err := parseFDs(oob[:oobn])
		if err != nil {
			return err
		}
		if n < headerSize {
			if _, err := io.ReadFull(b.conn, buf[n:headerSize]); err != nil {
				closeAll(fds)
				return fmt.Errorf("short message header: %w", err)
			}
		}
		request := binary.LittleEndian.Uint32(buf[0:])
		flags := binary.LittleEndian.Uint32(buf[4:])
		size := binary.LittleEndian.Uint32(buf[8:])
		if flags&0x3 != flagVersion || size > maxPayload {
			closeAll(fds)
			return fmt.Errorf("bad message: request %d flags %#x size %d", request, flags, size)
		}
		payload := buf[headerSize : headerSize+int(size)]
		if _, err := io.ReadFull(b.conn, payload); err != nil {
			closeAll(fds)
			return fmt.Errorf("short message %d: %w", request, err)
		}
		reply, err := b.handle(request, payload, fds)
		if err != nil {
			return fmt.Errorf("request %d: %w", request, err)
		}
		if reply == nil && flags&flagNeedReply != 0 && b.protocol&protocolReplyAck != 0 {
			reply = make([]byte, 8) // success
		}
		if reply != nil {
			out := make([]byte, headerSize+len(reply))
			binary.LittleEndian.PutUint32(out[0:], request)
			binary.LittleEndian.PutUint32(out[4:], flagVersion|flagReply)
			binary.LittleEndian.PutUint32(out[8:], uint32(len(reply)))
			copy(out[headerSize:], reply)
			if _, err := b.conn.Write(out); err != nil {
				return err
			}
		}
	}
}

func parseFDs(oob []byte) ([]int, error) {
	if len(oob) == 0 {
		return nil, nil
	}
	messages, err := unix.ParseSocketControlMessage(oob)
	if err != nil {
		return nil, err
	}
	var fds []int
	for _, m := range messages {
		got, err := unix.ParseUnixRights(&m)
		if err != nil {
			closeAll(fds)
			return nil, err
		}
		fds = append(fds, got...)
	}
	return fds, nil
}

func closeAll(fds []int) {
	for _, fd := range fds {
		_ = unix.Close(fd)
	}
}

func u64(payload []byte) (uint64, error) {
	if len(payload) != 8 {
		return 0, fmt.Errorf("payload %d bytes, want 8", len(payload))
	}
	return binary.LittleEndian.Uint64(payload), nil
}

func u64Reply(v uint64) []byte {
	out := make([]byte, 8)
	binary.LittleEndian.PutUint64(out, v)
	return out
}

func (b *backend) handle(request uint32, payload []byte, fds []int) ([]byte, error) {
	takesFD := request == reqSetMemTable || request == reqSetVringKick || request == reqSetVringCall ||
		request == reqSetVringErr
	if !takesFD && len(fds) > 0 {
		closeAll(fds)
		return nil, errors.New("unexpected descriptors")
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	switch request {
	case reqGetFeatures:
		return u64Reply(offeredFeatures), nil
	case reqSetFeatures:
		v, err := u64(payload)
		if err != nil {
			return nil, err
		}
		if v&^uint64(offeredFeatures) != 0 || v&featureVersion1 == 0 {
			return nil, fmt.Errorf("features %#x: not offered, or no VIRTIO_F_VERSION_1", v)
		}
		b.features = v
		return nil, nil
	case reqGetProtocolFeatures:
		return u64Reply(offeredProtocolFeature), nil
	case reqSetProtocolFeatures:
		v, err := u64(payload)
		if err != nil {
			return nil, err
		}
		if v&^uint64(offeredProtocolFeature) != 0 {
			return nil, fmt.Errorf("protocol features %#x not offered", v)
		}
		b.protocol = v
		return nil, nil
	case reqSetOwner:
		return nil, nil
	case reqResetOwner:
		return nil, errors.New("reset requested")
	case reqSetMemTable:
		return nil, b.setMemTable(payload, fds)
	case reqSetVringNum, reqSetVringBase, reqSetVringEnable, reqGetVringBase:
		if len(payload) != 8 {
			return nil, fmt.Errorf("vring state %d bytes", len(payload))
		}
		index := binary.LittleEndian.Uint32(payload)
		num := binary.LittleEndian.Uint32(payload[4:])
		if index > txQueue {
			return nil, fmt.Errorf("queue %d", index)
		}
		q := &b.queues[index]
		switch request {
		case reqSetVringNum:
			if num == 0 || num > maxQueueSize || num&(num-1) != 0 || b.started {
				return nil, fmt.Errorf("queue size %d", num)
			}
			q.size = uint16(num)
		case reqSetVringBase:
			if num > 0xffff || b.started {
				return nil, fmt.Errorf("queue base %d", num)
			}
			q.lastAvail, q.usedIdx = uint16(num), uint16(num)
		case reqSetVringEnable:
			q.enabled = num == 1
		case reqGetVringBase:
			// The frontend is stopping the ring: the session ends here.
			out := make([]byte, 8)
			binary.LittleEndian.PutUint32(out, index)
			binary.LittleEndian.PutUint32(out[4:], uint32(q.lastAvail))
			return out, nil
		}
		return nil, nil
	case reqSetVringAddr:
		return nil, b.setVringAddr(payload)
	case reqSetVringKick, reqSetVringCall, reqSetVringErr:
		return nil, b.setVringFD(request, payload, fds)
	default:
		return nil, fmt.Errorf("unsupported request")
	}
}

func (b *backend) setMemTable(payload []byte, fds []int) error {
	defer closeAll(fds)
	if b.started || len(b.regions) > 0 {
		return errors.New("memory table replaced while running")
	}
	if len(payload) < 8 {
		return errors.New("short memory table")
	}
	count := binary.LittleEndian.Uint32(payload)
	if count == 0 || count > maxRegions || len(payload) != 8+int(count)*32 || len(fds) != int(count) {
		return fmt.Errorf("memory table: %d regions, %d bytes, %d descriptors", count, len(payload), len(fds))
	}
	for i := 0; i < int(count); i++ {
		p := payload[8+i*32:]
		r := region{guestAddr: binary.LittleEndian.Uint64(p), size: binary.LittleEndian.Uint64(p[8:]),
			userAddr: binary.LittleEndian.Uint64(p[16:]), offset: binary.LittleEndian.Uint64(p[24:])}
		if r.size == 0 || r.size > 1<<40 || r.offset > 1<<40 || r.guestAddr+r.size < r.guestAddr || r.userAddr+r.size < r.userAddr {
			return fmt.Errorf("region %d invalid", i)
		}
		mapping, err := unix.Mmap(fds[i], 0, int(r.size+r.offset), unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
		if err != nil {
			for _, m := range b.regions {
				_ = unix.Munmap(m.mapping)
			}
			b.regions = nil
			return fmt.Errorf("map region %d: %w", i, err)
		}
		r.mapping = mapping
		b.regions = append(b.regions, r)
	}
	return nil
}

// guest translates a guest physical range to the backend's mapping.
func (b *backend) guest(addr, length uint64) ([]byte, error) {
	for _, r := range b.regions {
		if addr >= r.guestAddr && addr-r.guestAddr <= r.size && length <= r.size-(addr-r.guestAddr) {
			start := r.offset + (addr - r.guestAddr)
			return r.mapping[start : start+length : start+length], nil
		}
	}
	return nil, fmt.Errorf("guest range %#x+%d outside guest memory", addr, length)
}

// user translates a frontend virtual address range (vring addresses).
func (b *backend) user(addr, length uint64) ([]byte, error) {
	for _, r := range b.regions {
		if addr >= r.userAddr && addr-r.userAddr <= r.size && length <= r.size-(addr-r.userAddr) {
			start := r.offset + (addr - r.userAddr)
			return r.mapping[start : start+length : start+length], nil
		}
	}
	return nil, fmt.Errorf("frontend range %#x+%d outside guest memory", addr, length)
}

func (b *backend) setVringAddr(payload []byte) error {
	if len(payload) != 40 {
		return fmt.Errorf("vring address %d bytes", len(payload))
	}
	index := binary.LittleEndian.Uint32(payload)
	if index > txQueue || b.started {
		return fmt.Errorf("vring address for queue %d", index)
	}
	q := &b.queues[index]
	if q.size == 0 || len(b.regions) == 0 {
		return errors.New("vring address before its size or the memory table")
	}
	q.descAddr = binary.LittleEndian.Uint64(payload[8:])
	q.usedAddr = binary.LittleEndian.Uint64(payload[16:])
	q.availAddr = binary.LittleEndian.Uint64(payload[24:])
	n := uint64(q.size)
	var err error
	if q.desc, err = b.user(q.descAddr, 16*n); err != nil {
		return err
	}
	if q.avail, err = b.user(q.availAddr, 4+2*n+2); err != nil {
		return err
	}
	if q.used, err = b.user(q.usedAddr, 4+8*n+2); err != nil {
		return err
	}
	if q.descAddr%16 != 0 || q.availAddr%2 != 0 || q.usedAddr%4 != 0 {
		return errors.New("misaligned ring")
	}
	return nil
}

func (b *backend) setVringFD(request uint32, payload []byte, fds []int) error {
	v, err := u64(payload)
	if err != nil {
		closeAll(fds)
		return err
	}
	index := v & 0xff
	noFD := v&vringNoFD != 0
	if index > txQueue || v&^uint64(0x1ff) != 0 || (noFD && len(fds) != 0) || (!noFD && len(fds) != 1) {
		closeAll(fds)
		return fmt.Errorf("vring descriptor message %#x with %d descriptors", v, len(fds))
	}
	if request == reqSetVringErr {
		closeAll(fds)
		return nil
	}
	if noFD {
		return errors.New("polling mode (no eventfd) is not supported")
	}
	if err := unix.SetNonblock(fds[0], true); err != nil {
		closeAll(fds)
		return err
	}
	file := os.NewFile(uintptr(fds[0]), "vhost-eventfd")
	q := &b.queues[index]
	if request == reqSetVringCall {
		if old := q.call.Swap(file); old != nil {
			_ = old.Close()
		}
		return nil
	}
	if q.kick != nil || q.desc == nil || q.call.Load() == nil {
		_ = file.Close()
		return fmt.Errorf("kick for queue %d out of order", index)
	}
	q.kick = file
	q.ready = true
	if b.queues[rxQueue].ready && b.queues[txQueue].ready && !b.started {
		b.started = true
		b.wg.Add(2)
		go b.transmitLoop()
		go b.receiveLoop()
	}
	return nil
}

// MARK: virtqueues

type descriptor struct {
	addr  uint64
	len   uint32
	flags uint16
	next  uint16
}

func (q *queue) descriptor(i uint16) descriptor {
	d := q.desc[16*int(i):]
	return descriptor{binary.LittleEndian.Uint64(d), binary.LittleEndian.Uint32(d[8:]),
		binary.LittleEndian.Uint16(d[12:]), binary.LittleEndian.Uint16(d[14:])}
}

func load16(b []byte, offset int) uint16 {
	return uint16(atomic.LoadUint32((*uint32)(unsafe.Pointer(&b[offset&^3]))) >> (8 * uint(offset&3)))
}

// availIdx is the driver's avail.idx (offset 2), read with acquire semantics.
func (q *queue) availIdx() uint16 { return load16(q.avail, 2) }

// pop returns the next available head, or false if the ring is empty.
func (q *queue) pop() (uint16, bool, error) {
	if q.lastAvail == q.availIdx() {
		return 0, false, nil
	}
	head := binary.LittleEndian.Uint16(q.avail[4+2*int(q.lastAvail%q.size):])
	if head >= q.size {
		return 0, false, fmt.Errorf("avail head %d out of range", head)
	}
	q.lastAvail++
	return head, true, nil
}

// push publishes a used element and then used.idx (release).
func (q *queue) push(head uint16, length uint32) {
	e := q.used[4+8*int(q.usedIdx%q.size):]
	binary.LittleEndian.PutUint32(e, uint32(head))
	binary.LittleEndian.PutUint32(e[4:], length)
	q.usedIdx++
	atomic.StoreUint32((*uint32)(unsafe.Pointer(&q.used[0])), uint32(q.usedIdx)<<16) // flags 0: always notify me
}

func (q *queue) notify() {
	var one [8]byte
	binary.LittleEndian.PutUint64(one[:], 1)
	if call := q.call.Load(); call != nil {
		_, _ = call.Write(one[:])
	}
}

// chain walks a descriptor chain, checking every link against the queue and
// every buffer against guest memory.
func (b *backend) chain(q *queue, head uint16, write bool, visit func([]byte) error) error {
	i, steps, total := head, 0, uint64(0)
	for {
		if steps++; steps > int(q.size) {
			return errors.New("descriptor chain loops")
		}
		d := q.descriptor(i)
		if d.flags&descIndirect != 0 {
			return errors.New("indirect descriptor (not negotiated)")
		}
		if (d.flags&descWrite != 0) != write {
			return fmt.Errorf("descriptor %d: writable flag %v on the wrong queue", i, d.flags&descWrite != 0)
		}
		if total += uint64(d.len); total > MaxFrame+netHeaderSize+uint64(q.size)*4096 {
			return errors.New("descriptor chain too long")
		}
		buf, err := b.guest(d.addr, uint64(d.len))
		if err != nil {
			return err
		}
		if err := visit(buf); err != nil {
			return err
		}
		if d.flags&descNext == 0 {
			return nil
		}
		if d.next >= q.size {
			return fmt.Errorf("descriptor next %d out of range", d.next)
		}
		i = d.next
	}
}

func (b *backend) transmitLoop() {
	defer b.wg.Done()
	q := &b.queues[txQueue]
	var event [8]byte
	frame := make([]byte, 0, MaxFrame+netHeaderSize)
	for {
		if _, err := q.kick.Read(event[:]); err != nil {
			b.fail(fmt.Errorf("transmit kick: %w", err))
			return
		}
		for {
			head, ok, err := q.pop()
			if err != nil {
				b.fail(err)
				return
			}
			if !ok {
				break
			}
			frame = frame[:0]
			err = b.chain(q, head, false, func(buf []byte) error {
				if len(frame)+len(buf) > MaxFrame+netHeaderSize {
					return errors.New("transmitted frame exceeds the maximum")
				}
				frame = append(frame, buf...)
				return nil
			})
			if err != nil {
				b.fail(fmt.Errorf("transmit: %w", err))
				return
			}
			q.push(head, 0)
			if len(frame) > netHeaderSize {
				if _, err := b.frames.Write(frame[netHeaderSize:]); err != nil {
					b.fail(fmt.Errorf("frames socket: %w", err))
					return
				}
				atomic.AddUint64(&b.stats.TxFrames, 1)
			}
		}
		q.notify()
	}
}

func (b *backend) receiveLoop() {
	defer b.wg.Done()
	q := &b.queues[rxQueue]
	frame := make([]byte, MaxFrame+1)
	for {
		n, err := b.frames.Read(frame)
		if err != nil {
			select {
			case <-b.done:
			default:
				b.fail(fmt.Errorf("frames socket: %w", err))
			}
			return
		}
		if n > MaxFrame {
			atomic.AddUint64(&b.stats.RxDropped, 1)
			continue
		}
		head, ok, err := q.pop()
		if err != nil {
			b.fail(err)
			return
		}
		if !ok { // the guest posted no buffer: drop, as a NIC would
			atomic.AddUint64(&b.stats.RxDropped, 1)
			continue
		}
		var header [netHeaderSize]byte
		binary.LittleEndian.PutUint16(header[10:], 1) // num_buffers
		pending := [][]byte{header[:], frame[:n]}
		written := 0
		err = b.chain(q, head, true, func(buf []byte) error {
			for len(buf) > 0 && len(pending) > 0 {
				c := copy(buf, pending[0])
				buf = buf[c:]
				written += c
				pending[0] = pending[0][c:]
				if len(pending[0]) == 0 {
					pending = pending[1:]
				}
			}
			return nil
		})
		if err != nil {
			b.fail(fmt.Errorf("receive: %w", err))
			return
		}
		if len(pending) > 0 { // the buffer was too small: return it empty, drop the frame
			q.push(head, 0)
			atomic.AddUint64(&b.stats.RxDropped, 1)
		} else {
			q.push(head, uint32(written))
			atomic.AddUint64(&b.stats.RxFrames, 1)
		}
		q.notify()
	}
}
