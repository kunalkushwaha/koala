package session

import (
	"encoding/binary"
	"net"
	"sync/atomic"
)

const (
	ethernetHeader = 14
	etherTypeIPv4  = 0x0800
	etherTypeARP   = 0x0806
	etherTypeIPv6  = 0x86dd
)

type frameGuard struct {
	net.Conn
	guestMAC [6]byte
	guestIP  [4]byte
	events   *eventSink
	dropped  atomic.Uint64
}

func newFrameGuard(conn net.Conn, guestMAC net.HardwareAddr, guestIP net.IP, events *eventSink) *frameGuard {
	g := &frameGuard{Conn: conn, events: events}
	copy(g.guestMAC[:], guestMAC)
	copy(g.guestIP[:], guestIP.To4())
	return g
}

func (g *frameGuard) Read(buffer []byte) (int, error) {
	for {
		n, err := g.Conn.Read(buffer)
		if err != nil {
			return n, err
		}
		reason := g.validate(buffer[:n])
		if reason == "" {
			return n, nil
		}
		g.dropped.Add(1)
		g.events.emit("frame-denied", map[string]any{"reason": reason, "size": n})
	}
}

func (g *frameGuard) validate(frame []byte) string {
	if len(frame) < ethernetHeader {
		return "short-ethernet"
	}
	if len(frame) > 1514 {
		return "oversized-ethernet"
	}
	if string(frame[6:12]) != string(g.guestMAC[:]) {
		return "spoofed-source-mac"
	}
	switch binary.BigEndian.Uint16(frame[12:14]) {
	case etherTypeIPv4:
		if len(frame) < ethernetHeader+20 {
			return "short-ipv4"
		}
		versionIHL := frame[ethernetHeader]
		headerLength := int(versionIHL&0x0f) * 4
		if versionIHL>>4 != 4 || headerLength < 20 || len(frame) < ethernetHeader+headerLength {
			return "malformed-ipv4"
		}
		totalLength := int(binary.BigEndian.Uint16(frame[ethernetHeader+2 : ethernetHeader+4]))
		if totalLength < headerLength || totalLength > len(frame)-ethernetHeader {
			return "malformed-ipv4-length"
		}
		if string(frame[ethernetHeader+12:ethernetHeader+16]) != string(g.guestIP[:]) {
			return "spoofed-source-ip"
		}
		fragment := binary.BigEndian.Uint16(frame[ethernetHeader+6 : ethernetHeader+8])
		if fragment&0x3fff != 0 {
			return "fragmented-ipv4"
		}
		return ""
	case etherTypeARP:
		if len(frame) < ethernetHeader+28 {
			return "short-arp"
		}
		if frame[ethernetHeader+4] != 6 || frame[ethernetHeader+5] != 4 {
			return "malformed-arp"
		}
		if string(frame[ethernetHeader+8:ethernetHeader+14]) != string(g.guestMAC[:]) {
			return "spoofed-arp-mac"
		}
		if string(frame[ethernetHeader+14:ethernetHeader+18]) != string(g.guestIP[:]) {
			return "spoofed-arp-ip"
		}
		return ""
	case etherTypeIPv6:
		return "unsupported-ipv6"
	default:
		return "unsupported-ethertype"
	}
}
