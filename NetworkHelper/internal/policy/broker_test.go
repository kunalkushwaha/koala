package policy

import (
	"net/netip"
	"testing"
)

func brokerFixture(t *testing.T, internet bool) *Compiled {
	t.Helper()
	p, err := Compile(Policy{
		SchemaVersion: SchemaVersion, VMID: "vm-1", RunID: "run-1", SpecGeneration: 1,
		RouteRevision: 1, Internet: internet, GuestAddress: "192.168.127.2",
		GuestMAC: "5a:94:ef:e4:0c:ee", GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd",
		ProtectedPrefixes: []string{"198.19.0.0/16"},
		Aliases:           []Alias{{Name: "host-1.koala.internal", GuestAddress: "198.19.0.1", FinalAddress: "127.0.0.1"}},
		Grants:            []Grant{{Kind: "host-service", Protocol: TCP, Address: "127.0.0.1", Port: 8080}},
		Brokers:           []Broker{{Name: "Anthropic", GuestAddress: "198.19.0.2"}},
		MaxActiveFlows:    8, MaxDNSAnswers: 4,
	})
	if err != nil {
		t.Fatal(err)
	}
	return p
}

// B01A2: a broker alias answers TCP 80 only, internet on or off, ahead of
// the protected-prefix check its address would otherwise hit.
func TestBrokerAliasAuthorizesOnlyTCP80(t *testing.T) {
	for _, internet := range []bool{false, true} {
		p := brokerFixture(t, internet)
		alias := netip.MustParseAddr("198.19.0.2")
		cases := []struct {
			protocol Protocol
			port     uint16
			allowed  bool
			reason   string
		}{
			{TCP, 80, true, "broker"},
			{TCP, 443, false, "broker-port"},
			{TCP, 8080, false, "broker-port"},
			{UDP, 80, false, "broker-port"},
		}
		for _, c := range cases {
			d := p.Authorize(c.protocol, alias, c.port, 1)
			if d.Allowed != c.allowed || d.Reason != c.reason {
				t.Fatalf("internet=%v %s/%d: %#v", internet, c.protocol, c.port, d)
			}
		}
		// A neighbouring address in the alias pool stays protected.
		if d := p.Authorize(TCP, netip.MustParseAddr("198.19.0.3"), 80, 1); d.Allowed || d.Reason != "protected-prefix" {
			t.Fatalf("unassigned alias address: %#v", d)
		}
		if name, ok := p.BrokerAt(alias); !ok || name != "Anthropic" {
			t.Fatalf("BrokerAt: %q %v", name, ok)
		}
		if address, ok := p.ResolveAlias("anthropic.broker.koala.internal."); !ok || address != alias {
			t.Fatalf("broker DNS name: %v %v", address, ok)
		}
		if address, ok := p.ResolveAlias("ANTHROPIC.Broker.Koala.Internal"); !ok || address != alias {
			t.Fatalf("broker DNS name is case-insensitive: %v %v", address, ok)
		}
	}
}

func TestBrokerGrantsAreValidated(t *testing.T) {
	base := func(brokers []Broker) Policy {
		return Policy{SchemaVersion: SchemaVersion, VMID: "v", RunID: "r", SpecGeneration: 1, RouteRevision: 1,
			GuestAddress: "192.168.127.2", GuestMAC: "5a:94:ef:e4:0c:ee", GatewayAddress: "192.168.127.1",
			GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 8, MaxDNSAnswers: 4,
			Aliases: []Alias{{Name: "host-1.koala.internal", GuestAddress: "198.19.0.1", FinalAddress: "127.0.0.1"}},
			Brokers: brokers}
	}
	bad := map[string][]Broker{
		"bad name":            {{Name: "-x", GuestAddress: "198.19.0.2"}},
		"dotted traversal":    {{Name: "a/b", GuestAddress: "198.19.0.2"}},
		"collides with alias": {{Name: "x", GuestAddress: "198.19.0.1"}},
		"collides with guest": {{Name: "x", GuestAddress: "192.168.127.2"}},
		"duplicate address":   {{Name: "x", GuestAddress: "198.19.0.2"}, {Name: "y", GuestAddress: "198.19.0.2"}},
		"duplicate name":      {{Name: "x", GuestAddress: "198.19.0.2"}, {Name: "X", GuestAddress: "198.19.0.3"}},
		"ipv6":                {{Name: "x", GuestAddress: "::1"}},
	}
	for label, brokers := range bad {
		if _, err := Compile(base(brokers)); err == nil {
			t.Fatalf("%s accepted", label)
		}
	}
	nine := []Broker{}
	for i := 0; i < 9; i++ {
		nine = append(nine, Broker{Name: string(rune('a' + i)), GuestAddress: netip.AddrFrom4([4]byte{198, 19, 0, byte(10 + i)}).String()})
	}
	if _, err := Compile(base(nine)); err == nil {
		t.Fatal("nine brokers accepted")
	}
}
