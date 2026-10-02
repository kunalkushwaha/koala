package session

import (
	"encoding/binary"
	"net"
	"testing"
)

func validIPv4Frame() []byte {
	frame := make([]byte, 14+20)
	copy(frame[0:6], []byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xdd})
	copy(frame[6:12], []byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee})
	binary.BigEndian.PutUint16(frame[12:14], etherTypeIPv4)
	frame[14] = 0x45
	binary.BigEndian.PutUint16(frame[16:18], 20)
	copy(frame[26:30], net.ParseIP("192.168.127.2").To4())
	copy(frame[30:34], net.ParseIP("1.1.1.1").To4())
	return frame
}

func TestFrameGuardRejectsGuestIdentitySpoofing(t *testing.T) {
	mac, _ := net.ParseMAC("5a:94:ef:e4:0c:ee")
	guard := newFrameGuard(nil, mac, net.ParseIP("192.168.127.2"), nil)
	valid := validIPv4Frame()
	if reason := guard.validate(valid); reason != "" {
		t.Fatalf("valid frame: %s", reason)
	}

	spoofedMAC := append([]byte(nil), valid...)
	spoofedMAC[11] = 0xef
	if reason := guard.validate(spoofedMAC); reason != "spoofed-source-mac" {
		t.Fatalf("MAC: %s", reason)
	}
	spoofedIP := append([]byte(nil), valid...)
	copy(spoofedIP[26:30], net.ParseIP("192.168.127.3").To4())
	if reason := guard.validate(spoofedIP); reason != "spoofed-source-ip" {
		t.Fatalf("IP: %s", reason)
	}
	ipv6 := append([]byte(nil), valid...)
	binary.BigEndian.PutUint16(ipv6[12:14], etherTypeIPv6)
	if reason := guard.validate(ipv6); reason != "unsupported-ipv6" {
		t.Fatalf("IPv6: %s", reason)
	}
	fragment := append([]byte(nil), valid...)
	binary.BigEndian.PutUint16(fragment[20:22], 1)
	if reason := guard.validate(fragment); reason != "fragmented-ipv4" {
		t.Fatalf("fragment: %s", reason)
	}
	badLength := append([]byte(nil), valid...)
	binary.BigEndian.PutUint16(badLength[16:18], 1200)
	if reason := guard.validate(badLength); reason != "malformed-ipv4-length" {
		t.Fatalf("length: %s", reason)
	}
}

type trackedCloser struct{ closed bool }

func (c *trackedCloser) Close() error { c.closed = true; return nil }

func TestFlowSetBoundsAndRevokes(t *testing.T) {
	flows := newFlowSet(2)
	a, b, c := &trackedCloser{}, &trackedCloser{}, &trackedCloser{}
	if _, err := flows.add(a); err != nil {
		t.Fatal(err)
	}
	if _, err := flows.add(b); err != nil {
		t.Fatal(err)
	}
	if _, err := flows.add(c); err == nil {
		t.Fatal("expected quota rejection")
	}
	if count := flows.closeAll(); count != 2 {
		t.Fatalf("closed %d", count)
	}
	if !a.closed || !b.closed || c.closed {
		t.Fatalf("unexpected close state: %v %v %v", a.closed, b.closed, c.closed)
	}
	if flows.count() != 0 {
		t.Fatal("flows retained after revoke")
	}
}

func TestPendingDialQuotaIsNonblockingAndReusable(t *testing.T) {
	s := &Session{pending: make(chan struct{}, 1)}
	if !s.beginDial() {
		t.Fatal("first pending dial rejected")
	}
	if s.beginDial() {
		t.Fatal("pending dial quota exceeded")
	}
	s.endDial()
	if !s.beginDial() {
		t.Fatal("released pending dial was not reusable")
	}
	s.endDial()
}
