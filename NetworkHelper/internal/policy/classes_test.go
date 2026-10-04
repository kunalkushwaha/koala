package policy

import (
	"math/rand"
	"net/netip"
	"testing"
)

// S01A1: grant kinds, protected and host classes, and their precedence.

func classPolicy(t *testing.T, grants []Grant, internet bool) (*Compiled, error) {
	t.Helper()
	return Compile(Policy{
		SchemaVersion: SchemaVersion, VMID: "vm-1", RunID: "run-1", SpecGeneration: 1,
		RouteRevision: 3, Internet: internet, GuestAddress: "192.168.127.2",
		GuestMAC: "5a:94:ef:e4:0c:ee", GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd",
		// A public-address LAN (VPN/connected route) and a private LAN.
		ProhibitedPrefixes: []string{"192.168.1.0/24", "203.0.113.0/24"},
		// Koala guest pool and an active peer guest.
		ProtectedPrefixes: []string{"192.168.127.0/24", "10.88.0.0/16"},
		HostPrefixes:      []string{"192.168.1.5/32", "203.0.113.4/32"},
		Grants:            grants, MaxActiveFlows: 8, MaxDNSAnswers: 4,
	})
}

func TestLANGrantsMatchOnlyTheirCIDRProtocolAndPortAndNeverTheHost(t *testing.T) {
	p, err := classPolicy(t, []Grant{
		{Kind: "lan", Protocol: TCP, CIDR: "192.168.1.0/24", Port: 22},
		{Kind: "lan", Protocol: UDP, CIDR: "203.0.113.0/24", Port: 5353},
		{Kind: "host-service", Protocol: TCP, Address: "192.168.1.5", Port: 8080},
	}, true)
	if err != nil {
		t.Fatal(err)
	}
	for _, check := range []struct {
		protocol Protocol
		address  string
		port     uint16
		allowed  bool
		reason   string
	}{
		{TCP, "192.168.1.8", 22, true, "lan-grant"},
		{TCP, "192.168.1.8", 23, false, "prohibited-prefix"},
		{UDP, "192.168.1.8", 22, false, "prohibited-prefix"},
		{TCP, "192.168.2.8", 22, false, "prohibited-prefix"},
		{TCP, "192.168.1.5", 22, false, "host-address"}, // LAN never reaches the host
		{TCP, "192.168.1.5", 8080, true, "host-service-grant"},
		{UDP, "203.0.113.9", 5353, true, "lan-grant"}, // public-address LAN
		{UDP, "203.0.113.4", 5353, false, "host-address"},
		{TCP, "203.0.113.9", 443, false, "prohibited-prefix"},
		{TCP, "192.168.127.9", 22, false, "protected-prefix"}, // peer guest
		{TCP, "10.88.0.7", 443, false, "protected-prefix"},
		{UDP, "169.254.169.254", 80, false, "protected-prefix"}, // metadata
		{TCP, "1.1.1.1", 443, true, "internet"},
	} {
		d := p.Authorize(check.protocol, netip.MustParseAddr(check.address), check.port, 3)
		if d.Allowed != check.allowed || d.Reason != check.reason {
			t.Errorf("%s %s:%d: allowed=%v reason=%q", check.protocol, check.address, check.port, d.Allowed, d.Reason)
		}
	}
}

func TestGrantsCannotNameProtectedHostOrNeverGrantableDestinations(t *testing.T) {
	for _, grant := range []Grant{
		{Kind: "host-service", Protocol: TCP, Address: "192.168.127.9", Port: 1},    // guest pool
		{Kind: "host-service", Protocol: TCP, Address: "10.88.4.4", Port: 1},        // active guest
		{Kind: "host-service", Protocol: TCP, Address: "169.254.169.254", Port: 80}, // metadata
		{Kind: "host-service", Protocol: UDP, Address: "224.0.0.251", Port: 5353},
		{Kind: "host-service", Protocol: TCP, Address: "0.0.0.0", Port: 80},
		{Kind: "host-service", Protocol: TCP, Address: "2001:db8::1", Port: 80},
		{Kind: "host-service", Protocol: TCP, CIDR: "1.2.3.0/24", Port: 80},
		{Kind: "lan", Protocol: TCP, CIDR: "10.0.0.0/8", Port: 22}, // covers the guest pool
		{Kind: "lan", Protocol: TCP, CIDR: "127.0.0.0/8", Port: 22},
		{Kind: "lan", Protocol: TCP, CIDR: "169.254.0.0/16", Port: 22},
		{Kind: "lan", Protocol: TCP, CIDR: "192.168.1.9/24", Port: 22}, // not canonical
		{Kind: "lan", Protocol: TCP, CIDR: "2001:db8::/32", Port: 22},
		{Kind: "lan", Protocol: TCP, Address: "192.168.1.9", Port: 22},
		{Kind: "peer", Protocol: TCP, Address: "1.2.3.4", Port: 1},
		{Kind: "vm-service", Protocol: TCP, Address: "1.2.3.4", Port: 1},
		{Kind: "host-service", Protocol: "icmp", Address: "1.2.3.4", Port: 1},
		{Kind: "host-service", Protocol: TCP, Address: "1.2.3.4", Port: 0},
	} {
		if _, err := classPolicy(t, []Grant{grant}, true); err == nil {
			t.Errorf("accepted %+v", grant)
		}
	}
	duplicate := Grant{Kind: "lan", Protocol: TCP, CIDR: "192.168.1.16/28", Port: 22}
	if _, err := classPolicy(t, []Grant{duplicate, duplicate}, true); err == nil {
		t.Error("accepted a duplicate grant")
	}
}

func TestResumeFailsClosedWhenARouteChangeInvalidatesAGrant(t *testing.T) {
	p, err := classPolicy(t, []Grant{{Kind: "lan", Protocol: TCP, CIDR: "192.168.1.16/28", Port: 22}}, true)
	if err != nil {
		t.Fatal(err)
	}
	// The new revision says a Koala guest pool now occupies that LAN.
	if err := p.Resume(4, nil, []string{"192.168.1.0/24"}, nil); err == nil {
		t.Fatal("a grant overlapping the new protected set was kept")
	}
	if d := p.Authorize(TCP, netip.MustParseAddr("192.168.1.17"), 22, 3); !d.Allowed {
		t.Fatalf("the failed resume changed the active policy: %+v", d)
	}
	if err := p.Resume(5, []string{"192.168.1.0/24"}, []string{"192.168.127.0/24"}, []string{"192.168.1.5/32"}); err != nil {
		t.Fatal(err)
	}
	if d := p.Authorize(TCP, netip.MustParseAddr("192.168.1.17"), 22, 5); !d.Allowed || d.Reason != "lan-grant" {
		t.Fatalf("after a valid resume: %+v", d)
	}
}

func TestRebindingAndMappedAddressesAreClassifiedAtDialTime(t *testing.T) {
	p, err := classPolicy(t, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	// Whatever DNS returned, the final address decides.
	for _, address := range []string{"10.88.0.7", "::ffff:10.88.0.7", "192.168.1.5", "::ffff:192.168.1.5",
		"127.0.0.1", "192.168.1.8", "169.254.169.254", "::ffff:169.254.169.254", "fe80::1"} {
		if d := p.Authorize(TCP, netip.MustParseAddr(address), 443, 3); d.Allowed {
			t.Errorf("rebinding to %s allowed: %+v", address, d)
		}
	}
}

// A randomized invariant check across the whole IPv4 space: an allowed dial
// is never protected, and is either an exact grant, a LAN grant outside the
// host, or global internet with internet on.
func TestAuthorizationInvariantHoldsForRandomDestinations(t *testing.T) {
	grants := []Grant{
		{Kind: "lan", Protocol: TCP, CIDR: "192.168.1.0/24", Port: 22},
		{Kind: "host-service", Protocol: UDP, Address: "203.0.113.4", Port: 53},
	}
	for _, internet := range []bool{false, true} {
		p, err := classPolicy(t, grants, internet)
		if err != nil {
			t.Fatal(err)
		}
		random := rand.New(rand.NewSource(20261005))
		for i := 0; i < 200_000; i++ {
			var bytes [4]byte
			random.Read(bytes[:])
			if i%4 == 0 {
				bytes[0], bytes[1] = 192, 168 // dense coverage near the LAN and pool
			}
			address := netip.AddrFrom4(bytes)
			protocol := []Protocol{TCP, UDP}[random.Intn(2)]
			port := []uint16{22, 53, 443}[random.Intn(3)]
			d := p.Authorize(protocol, address, port, 3)
			if !d.Allowed {
				continue
			}
			if containedIn(p.protected, address) {
				t.Fatalf("protected %s allowed: %+v", address, d)
			}
			switch d.Reason {
			case "host-service-grant":
				if address != netip.MustParseAddr("203.0.113.4") || protocol != UDP || port != 53 {
					t.Fatalf("inexact host grant %s %s %d", address, protocol, port)
				}
			case "lan-grant":
				if !netip.MustParsePrefix("192.168.1.0/24").Contains(address) || containedIn(p.hosts, address) ||
					protocol != TCP || port != 22 {
					t.Fatalf("LAN grant leak %s %s %d", address, protocol, port)
				}
			case "internet":
				if !internet || !address.IsGlobalUnicast() || containedIn(p.prefixes, address) || containedIn(p.hosts, address) {
					t.Fatalf("internet leak %s (internet=%v)", address, internet)
				}
			default:
				t.Fatalf("unexpected allow reason %q", d.Reason)
			}
		}
	}
}
