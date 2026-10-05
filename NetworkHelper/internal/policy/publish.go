package policy

import (
	"fmt"
	"net/netip"
)

// Publish is one inbound listener requested by the VM spec (S01B1). The
// helper binds it on the host and forwards to the fixed guest address.
type Publish struct {
	Protocol    Protocol `json:"protocol"`
	Scope       string   `json:"scope"`
	HostAddress string   `json:"hostAddress"`
	HostPort    uint16   `json:"hostPort"`
	GuestPort   uint16   `json:"guestPort"`
}

// BindAddress parses and classifies a publish address: loopback scope
// takes 127/8 or ::1; LAN scope takes 0.0.0.0 or a unicast IPv4 address.
// Link-local, multicast, reserved, broadcast and other IPv6 are refused.
func BindAddress(scope, raw string) (netip.Addr, error) {
	address, err := netip.ParseAddr(raw)
	if err != nil || address.Zone() != "" || address.String() != raw {
		return netip.Addr{}, fmt.Errorf("host address %q is not a canonical numeric literal", raw)
	}
	switch scope {
	case "loopback":
		if address.Is4() && address.IsLoopback() || address == netip.IPv6Loopback() {
			return address, nil
		}
		return netip.Addr{}, fmt.Errorf("host address %s is not loopback; broader exposure needs scope lan", raw)
	case "lan":
		if !address.Is4() {
			return netip.Addr{}, fmt.Errorf("host address %s: only IPv4 may be published beyond loopback", raw)
		}
		if address.IsUnspecified() {
			return address, nil
		}
		if address.IsLoopback() {
			return netip.Addr{}, fmt.Errorf("host address %s is loopback; use scope loopback", raw)
		}
		for _, refused := range builtinNeverGrantable() {
			if netip.MustParsePrefix(refused).Contains(address) {
				return netip.Addr{}, fmt.Errorf("host address %s is not a unicast host address", raw)
			}
		}
		return address, nil
	default:
		return netip.Addr{}, fmt.Errorf("unsupported publish scope %q", scope)
	}
}

// PublishOverlap reports whether two binds of one protocol would contend
// for a port: equal addresses, or an IPv4 wildcard and any IPv4 address.
// Kernel-chosen ports (0) never overlap.
func PublishOverlap(a, b Publish) bool {
	if a.Protocol != b.Protocol || a.HostPort == 0 || a.HostPort != b.HostPort {
		return false
	}
	x, errX := netip.ParseAddr(a.HostAddress)
	y, errY := netip.ParseAddr(b.HostAddress)
	if errX != nil || errY != nil {
		return true
	}
	if x == y {
		return true
	}
	return x.Is4() && y.Is4() && (x.IsUnspecified() || y.IsUnspecified())
}

func validatePublish(entries []Publish) error {
	if len(entries) > 64 {
		return fmt.Errorf("at most 64 published ports")
	}
	for index, entry := range entries {
		if entry.Protocol != TCP && entry.Protocol != UDP {
			return fmt.Errorf("publish %d: unsupported protocol %q", index, entry.Protocol)
		}
		if entry.GuestPort == 0 {
			return fmt.Errorf("publish %d: guest port must be nonzero", index)
		}
		if _, err := BindAddress(entry.Scope, entry.HostAddress); err != nil {
			return fmt.Errorf("publish %d: %w", index, err)
		}
		for earlier := 0; earlier < index; earlier++ {
			if PublishOverlap(entries[earlier], entry) {
				return fmt.Errorf("publish %d overlaps publish %d", index, earlier)
			}
		}
	}
	return nil
}
