package session

import (
	"bytes"
	"encoding/binary"
	"net"
	"testing"
)

// S02A1: the frame guard never panics, and any frame it passes carries the
// guest's own MAC (and, for IPv4 and ARP, its own address), unfragmented.
func FuzzFrameGuard(f *testing.F) {
	mac := net.HardwareAddr{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee}
	ip := net.IPv4(192, 168, 127, 2).To4()
	guard := newFrameGuard(nil, mac, ip, nil)
	ipv4 := make([]byte, 14+20)
	copy(ipv4[6:12], mac)
	binary.BigEndian.PutUint16(ipv4[12:14], 0x0800)
	ipv4[14] = 0x45
	binary.BigEndian.PutUint16(ipv4[16:18], 20)
	copy(ipv4[26:30], ip)
	arp := make([]byte, 14+28)
	copy(arp[6:12], mac)
	binary.BigEndian.PutUint16(arp[12:14], 0x0806)
	arp[18], arp[19] = 6, 4
	copy(arp[22:28], mac)
	copy(arp[28:32], ip)
	for _, seed := range [][]byte{ipv4, arp, ipv4[:20], make([]byte, 1515), {}} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, frame []byte) {
		if guard.validate(frame) != "" {
			return
		}
		if len(frame) < 14 || len(frame) > 1514 || !bytes.Equal(frame[6:12], mac) {
			t.Fatalf("passed a frame without the guest's MAC or size: %x", frame)
		}
		switch binary.BigEndian.Uint16(frame[12:14]) {
		case 0x0800:
			if !bytes.Equal(frame[26:30], ip) || binary.BigEndian.Uint16(frame[20:22])&0x3fff != 0 {
				t.Fatalf("passed a spoofed or fragmented IPv4 frame: %x", frame)
			}
		case 0x0806:
			if !bytes.Equal(frame[22:28], mac) || !bytes.Equal(frame[28:32], ip) {
				t.Fatalf("passed a spoofed ARP frame: %x", frame)
			}
		default:
			t.Fatalf("passed ethertype %x", frame[12:14])
		}
	})
}
