package session

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

// S01A1: one guest UDP socket cannot retarget an authorized flow. Every new
// destination is a new forwarder request, authorized on its own; datagrams of
// an authorized flow reach only its connected outbound socket.

type recordingDialer struct {
	mu    sync.Mutex
	dials []string
}

func (d *recordingDialer) DialContext(_ context.Context, network, address string) (net.Conn, error) {
	d.mu.Lock()
	d.dials = append(d.dials, network+" "+address)
	d.mu.Unlock()
	local, remote := net.Pipe()
	go func() { _, _ = io.Copy(io.Discard, remote) }()
	return local, nil
}

func (d *recordingDialer) seen() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string(nil), d.dials...)
}

func checksum(header []byte) uint16 {
	var sum uint32
	for i := 0; i+1 < len(header); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(header[i:]))
	}
	for sum > 0xffff {
		sum = (sum >> 16) + (sum & 0xffff)
	}
	return ^uint16(sum)
}

func udpFrame(destination string, sourcePort, port uint16, payload []byte) []byte {
	frame := make([]byte, 14+20+8+len(payload))
	copy(frame[0:6], []byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xdd})
	copy(frame[6:12], []byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee})
	binary.BigEndian.PutUint16(frame[12:14], etherTypeIPv4)
	ip := frame[14:34]
	ip[0] = 0x45
	binary.BigEndian.PutUint16(ip[2:4], uint16(20+8+len(payload)))
	binary.BigEndian.PutUint16(ip[4:6], 7)
	binary.BigEndian.PutUint16(ip[6:8], 0x4000)
	ip[8], ip[9] = 64, 17
	copy(ip[12:16], net.ParseIP("192.168.127.2").To4())
	copy(ip[16:20], net.ParseIP(destination).To4())
	binary.BigEndian.PutUint16(ip[10:12], checksum(ip))
	udp := frame[34:]
	binary.BigEndian.PutUint16(udp[0:2], sourcePort)
	binary.BigEndian.PutUint16(udp[2:4], port)
	binary.BigEndian.PutUint16(udp[4:6], uint16(8+len(payload)))
	copy(udp[8:], payload)
	return frame
}

func TestUDPFlowsAreAuthorizedPerDestinationAndCannotBeRetargeted(t *testing.T) {
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: false, GuestAddress: "192.168.127.2", GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 8, MaxDNSAnswers: 4,
		Grants: []policy.Grant{{Kind: "host-service", Protocol: policy.UDP, Address: "203.0.113.9", Port: 5353}},
	})
	if err != nil {
		t.Fatal(err)
	}
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	helperFile, guestFile := os.NewFile(uintptr(pair[0]), "helper"), os.NewFile(uintptr(pair[1]), "guest")
	helperConn, err := net.FileConn(helperFile)
	if err != nil {
		t.Fatal(err)
	}
	guestConn, err := net.FileConn(guestFile)
	if err != nil {
		t.Fatal(err)
	}
	defer guestConn.Close()
	dialer := &recordingDialer{}
	var events bytes.Buffer
	var eventsMu sync.Mutex
	session, err := New(compiled, helperConn, writerFunc(func(p []byte) (int, error) {
		eventsMu.Lock()
		defer eventsMu.Unlock()
		return events.Write(p)
	}), dialer)
	if err != nil {
		t.Fatal(err)
	}
	control, closeControl := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- session.Run(control) }()
	defer func() { _ = closeControl.Close(); <-done; endStack(session) }()

	// The same guest socket sends to the granted destination, then to a
	// second destination and to the granted address on another port.
	for _, frame := range [][]byte{
		udpFrame("203.0.113.9", 40000, 5353, []byte("granted")),
		udpFrame("203.0.113.10", 40000, 5353, []byte("retarget-address")),
		udpFrame("203.0.113.9", 40000, 5354, []byte("retarget-port")),
		udpFrame("203.0.113.9", 40000, 5353, []byte("granted-again")),
	} {
		if _, err := guestConn.Write(frame); err != nil {
			t.Fatal(err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	// S01E: wait for the three decisions (the fourth datagram belongs to the
	// granted flow) and the granted dial, however slow the run.
	read := func() string {
		eventsMu.Lock()
		defer eventsMu.Unlock()
		return events.String()
	}
	log := read()
	for deadline := time.Now().Add(generous); time.Now().Before(deadline); log = read() {
		if strings.Count(log, `"kind":"dial-decision"`) >= 3 && len(dialer.seen()) >= 1 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	for _, want := range []string{`"finalAddress":"203.0.113.10"`, `"port":5354`} {
		if !strings.Contains(log, want) {
			t.Fatalf("no decision event with %s:\n%s", want, log)
		}
	}
	if dials := dialer.seen(); len(dials) != 1 || dials[0] != "udp4 203.0.113.9:5353" {
		t.Fatalf("outbound dials %v", dials)
	}
	if strings.Count(log, `"allowed":true`) != 1 {
		t.Fatalf("expected exactly one allowed decision:\n%s", log)
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }
