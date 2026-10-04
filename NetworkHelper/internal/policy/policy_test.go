package policy

import (
	"encoding/json"
	"net/netip"
	"testing"
)

func fixture(t *testing.T, internet bool) *Compiled {
	t.Helper()
	p, err := Compile(Policy{
		SchemaVersion: SchemaVersion, VMID: "vm-1", RunID: "run-1", SpecGeneration: 4,
		RouteRevision: 9, Internet: internet, GuestAddress: "192.168.127.2",
		GuestMAC: "5a:94:ef:e4:0c:ee", GatewayAddress: "192.168.127.1",
		GatewayMAC: "5a:94:ef:e4:0c:dd", ProhibitedPrefixes: []string{"8.8.8.0/24"},
		Grants:         []Grant{{Kind: "host-service", Protocol: TCP, Address: "::ffff:127.0.0.1", Port: 1443}},
		Aliases:        []Alias{{Name: "broker.koala.internal", GuestAddress: "192.0.2.10", FinalAddress: "127.0.0.1"}},
		MaxActiveFlows: 8, MaxDNSAnswers: 4,
	})
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestDefaultPolicyAndExactGrant(t *testing.T) {
	p := fixture(t, true)
	checks := []struct {
		name     string
		protocol Protocol
		address  string
		port     uint16
		allowed  bool
		reason   string
	}{
		{"public internet", TCP, "1.1.1.1", 443, true, "internet"},
		{"host denied", TCP, "127.0.0.1", 1444, false, "host-address"},
		{"private LAN denied", UDP, "192.168.1.8", 53, false, "prohibited-prefix"},
		{"public route snapshot denied", TCP, "8.8.8.8", 443, false, "prohibited-prefix"},
		{"peer range denied", TCP, "192.0.2.77", 80, false, "prohibited-prefix"},
		{"host alias granted", TCP, "192.0.2.10", 1443, true, "host-service-grant"},
		{"host alias wrong protocol", UDP, "192.0.2.10", 1443, false, "host-address"},
		{"mapped host grant", TCP, "::ffff:127.0.0.1", 1443, true, "host-service-grant"},
		{"native IPv6 denied", TCP, "2606:4700:4700::1111", 443, false, "unsupported-ipv6"},
	}
	for _, check := range checks {
		t.Run(check.name, func(t *testing.T) {
			d := p.Authorize(check.protocol, netip.MustParseAddr(check.address), check.port, 9)
			if d.Allowed != check.allowed || d.Reason != check.reason {
				t.Fatalf("got allowed=%v reason=%q", d.Allowed, d.Reason)
			}
		})
	}
}

func TestInternetDisabledKeepsGrant(t *testing.T) {
	p := fixture(t, false)
	if d := p.Authorize(TCP, netip.MustParseAddr("1.1.1.1"), 443, 9); d.Allowed || d.Reason != "internet-disabled" {
		t.Fatalf("public destination: %+v", d)
	}
	if d := p.Authorize(TCP, netip.MustParseAddr("192.0.2.10"), 1443, 9); !d.Allowed || d.Reason != "host-service-grant" {
		t.Fatalf("grant: %+v", d)
	}
}

func TestRouteUncertaintyAndRevision(t *testing.T) {
	p := fixture(t, true)
	p.Suspend()
	if d := p.Authorize(TCP, netip.MustParseAddr("1.1.1.1"), 443, 9); d.Allowed || d.Reason != "route-uncertain" {
		t.Fatalf("suspended: %+v", d)
	}
	if err := p.Resume(9, nil, nil, nil); err == nil {
		t.Fatal("expected stale revision rejection")
	}
	if err := p.Resume(10, []string{"1.1.1.0/24"}, nil, nil); err != nil {
		t.Fatal(err)
	}
	if d := p.Authorize(TCP, netip.MustParseAddr("1.1.1.1"), 443, 9); d.Allowed || d.Reason != "stale-route-revision" {
		t.Fatalf("stale caller: %+v", d)
	}
	if d := p.Authorize(TCP, netip.MustParseAddr("1.1.1.1"), 443, 10); d.Allowed || d.Reason != "prohibited-prefix" {
		t.Fatalf("new prohibited route: %+v", d)
	}
}

func TestRejectsPeerGrantAndUnknownJSON(t *testing.T) {
	p := fixture(t, true).Policy
	p.Grants = append(p.Grants, Grant{Kind: "peer-vm", Protocol: TCP, Address: "192.0.2.8", Port: 80})
	if _, err := Compile(p); err == nil {
		t.Fatal("expected peer grant rejection")
	}
	raw, err := json.Marshal(fixture(t, true).Policy)
	if err != nil {
		t.Fatal(err)
	}
	raw = append(raw[:len(raw)-1], []byte(`,"surprise":true}`)...)
	if _, err := Parse(raw); err == nil {
		t.Fatal("expected unknown field rejection")
	}
}

func TestAliasResolutionIsBounded(t *testing.T) {
	p := fixture(t, true)
	ip, ok := p.ResolveAlias("BROKER.KOALA.INTERNAL.")
	if !ok || ip.String() != "192.0.2.10" {
		t.Fatalf("got %s %v", ip, ok)
	}
	if _, ok := p.ResolveAlias("broker.example"); ok {
		t.Fatal("unexpected external alias")
	}
}

func TestEveryResolvedAddressIsAuthorizedIndependently(t *testing.T) {
	p := fixture(t, true)
	public := p.Authorize(TCP, netip.MustParseAddr("1.1.1.1"), 443, 9)
	privateRebind := p.Authorize(TCP, netip.MustParseAddr("10.0.0.7"), 443, 9)
	mappedPrivate := p.Authorize(TCP, netip.MustParseAddr("::ffff:10.0.0.7"), 443, 9)
	if !public.Allowed {
		t.Fatalf("public answer denied: %+v", public)
	}
	if privateRebind.Allowed || privateRebind.Reason != "prohibited-prefix" {
		t.Fatalf("private rebind allowed: %+v", privateRebind)
	}
	if mappedPrivate.Allowed || mappedPrivate.Reason != "prohibited-prefix" {
		t.Fatalf("mapped private rebind allowed: %+v", mappedPrivate)
	}
}
