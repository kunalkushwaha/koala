package policy

import (
	"fmt"
	"net/netip"
	"strings"
	"testing"
)

// W19A: domain grants in the policy.

func domainPolicy(internet bool, domains ...Domain) Policy {
	return Policy{
		SchemaVersion: SchemaVersion, VMID: "vm-1", RunID: "run-1", SpecGeneration: 4,
		RouteRevision: 9, Internet: internet, GuestAddress: "192.168.127.2",
		GuestMAC: "5a:94:ef:e4:0c:ee", GatewayAddress: "192.168.127.1",
		GatewayMAC: "5a:94:ef:e4:0c:dd", ProhibitedPrefixes: []string{"8.8.8.0/24"},
		HostPrefixes:   []string{"203.0.113.5/32"},
		Brokers:        []Broker{{Name: "openai", GuestAddress: "192.0.2.20"}},
		MaxActiveFlows: 8, MaxDNSAnswers: 4, Domains: domains,
	}
}

func TestDomainGrantsCompileAndRefuseBadForms(t *testing.T) {
	good := []Domain{{"pypi.org", 443}, {"pypi.org", 80}, {"*.pythonhosted.org", 443},
		{"*.example.co.uk", 443}, {"a-b.example-1.com", 8443}, {"x." + strings.Repeat("a", 63) + ".com", 443}}
	compiled, err := Compile(domainPolicy(false, good...))
	if err != nil {
		t.Fatalf("valid domains refused: %v", err)
	}
	if !compiled.HasDomains() {
		t.Fatal("HasDomains is false")
	}
	withoutDomains, err := Compile(domainPolicy(false))
	if err != nil || withoutDomains.HasDomains() {
		t.Fatalf("no domains: %v %v", err, withoutDomains.HasDomains())
	}
	if compiled.Digest() == withoutDomains.Digest() {
		t.Fatal("the digest does not cover domains")
	}

	long := strings.Repeat("a", 63)
	bad := map[string][]Domain{
		"internet on":        {{"pypi.org", 443}},
		"port zero":          {{"pypi.org", 0}},
		"duplicate":          {{"pypi.org", 443}, {"pypi.org", 443}},
		"one label":          {{"localhost", 443}},
		"uppercase":          {{"PyPI.org", 443}},
		"trailing dot":       {{"pypi.org.", 443}},
		"empty label":        {{"pypi..org", 443}},
		"leading hyphen":     {{"-pypi.org", 443}},
		"trailing hyphen":    {{"pypi-.org", 443}},
		"underscore":         {{"py_pi.org", 443}},
		"label too long":     {{long + "a.com", 443}},
		"name too long":      {{strings.Repeat(long+".", 4) + "com", 443}},
		"unicode":            {{"bücher.de", 443}},
		"ip literal":         {{"1.2.3.4", 443}}, // all-digit labels are LDH, but four labels of digits: refused below
		"wildcard tld":       {{"*.com", 443}},
		"inner wildcard":     {{"a.*.com", 443}},
		"bare wildcard":      {{"*", 443}},
		"double wildcard":    {{"*.*.example.com", 443}},
		"wildcard no dot":    {{"*example.com", 443}},
		"empty":              {{"", 443}},
		"space":              {{"py pi.org", 443}},
		"duplicate wildcard": {{"*.example.com", 443}, {"*.example.com", 443}},
	}
	for name, domains := range bad {
		internet := name == "internet on"
		if _, err := Compile(domainPolicy(internet, domains...)); err == nil {
			t.Errorf("%s: %v compiled", name, domains)
		}
	}
	tooMany := make([]Domain, MaxDomains+1)
	for i := range tooMany {
		tooMany[i] = Domain{fmt.Sprintf("h%d.example.com", i), 443}
	}
	if _, err := Compile(domainPolicy(false, tooMany...)); err == nil {
		t.Error("more than MaxDomains compiled")
	}
	if _, err := Compile(domainPolicy(false, tooMany[:MaxDomains]...)); err != nil {
		t.Errorf("MaxDomains refused: %v", err)
	}
}

// F4 (maintainer, 2026-11-11): a grant never covers a public suffix, from
// the PSL's ICANN or private section.
func TestDomainGrantsRefusePublicSuffixes(t *testing.T) {
	for _, tc := range []struct {
		grant, why string
	}{
		{"*.co.uk", "is a public suffix"},     // ICANN
		{"co.uk", "is a public suffix"},       // the exact suffix, too
		{"*.github.io", "is a public suffix"}, // private section
		{"github.io", "is a public suffix"},   // private section, exact
		{"*.githubusercontent.com", "is a public suffix"},
		{"*.xn--55qx5d.cn", "is a public suffix"}, // 公司.cn, punycode
		{"xn--55qx5d.cn", "is a public suffix"},
		{"*.amazonaws.com", "covers a public suffix"}, // s3.amazonaws.com is under it
	} {
		_, err := Compile(domainPolicy(false, Domain{tc.grant, 443}))
		want := fmt.Sprintf("domain %q %s: grant a host under it", tc.grant, tc.why)
		if err == nil || err.Error() != want {
			t.Errorf("%s: got %v, want %q", tc.grant, err, want)
		}
	}
	for _, grant := range []string{"*.pypi.org", "pypi.org", "files.pythonhosted.org",
		"raw.githubusercontent.com", "user.github.io", "*.user.github.io", "s3.amazonaws.com.example.com",
		"bucket.s3.amazonaws.com", "*.example.xn--fiqs8s", "example.xn--55qx5d.cn"} {
		if _, err := Compile(domainPolicy(false, Domain{grant, 443})); err != nil {
			t.Errorf("%s refused: %v", grant, err)
		}
	}
}

func TestDomainNamesMatchExactlyOrBySuffix(t *testing.T) {
	compiled, err := Compile(domainPolicy(false, Domain{"pypi.org", 443}, Domain{"*.example.com", 443},
		Domain{"api.example.com", 8443}))
	if err != nil {
		t.Fatal(err)
	}
	checks := []struct {
		raw  string
		port uint16
		want bool
	}{
		{"pypi.org", 443, true},
		{"PyPI.ORG.", 443, true},
		{"pypi.org", 80, false},
		{"www.pypi.org", 443, false},
		{"pypi.org.evil.com", 443, false},
		{"evilpypi.org", 443, false},
		{"a.example.com", 443, true},
		{"a.b.c.example.com", 443, true},
		{"example.com", 443, false},
		{"badexample.com", 443, false},
		{"api.example.com", 8443, true},
		{"other.example.com", 8443, false},
		{"", 443, false},
		{"bad name.example.com", 443, false},
	}
	for _, check := range checks {
		got := compiled.DomainGranted(NormalizeDomainName(check.raw), check.port)
		if got != check.want {
			t.Errorf("%q:%d granted=%v, want %v", check.raw, check.port, got, check.want)
		}
	}
	if !compiled.DomainNameGranted("api.example.com") || compiled.DomainNameGranted("example.com") ||
		!compiled.DomainNameGranted("x.example.com") || compiled.DomainNameGranted("") {
		t.Error("DomainNameGranted")
	}
}

func TestDomainPortsAreCandidatesOnlyForTCPWithInternetOff(t *testing.T) {
	compiled, err := Compile(domainPolicy(false, Domain{"pypi.org", 443}))
	if err != nil {
		t.Fatal(err)
	}
	checks := []struct {
		protocol Protocol
		address  string
		port     uint16
		allowed  bool
		reason   string
	}{
		{TCP, "151.101.0.223", 443, true, DomainCandidate},
		{UDP, "151.101.0.223", 443, false, "internet-disabled"},
		{TCP, "151.101.0.223", 80, false, "internet-disabled"},
		// The earlier checks still come first.
		{TCP, "192.168.1.8", 443, false, "prohibited-prefix"},
		{TCP, "8.8.8.8", 443, false, "prohibited-prefix"},
		{TCP, "127.0.0.1", 443, false, "host-address"},
		{TCP, "203.0.113.5", 443, false, "host-address"},
		{TCP, "192.0.2.20", 443, false, "broker-port"},
	}
	for _, check := range checks {
		d := compiled.Authorize(check.protocol, netip.MustParseAddr(check.address), check.port, 9)
		if d.Allowed != check.allowed || d.Reason != check.reason {
			t.Errorf("%s %s:%d: allowed=%v reason=%q", check.protocol, check.address, check.port, d.Allowed, d.Reason)
		}
	}
	// Without domains, nothing changes.
	plain, _ := Compile(domainPolicy(false))
	if d := plain.Authorize(TCP, netip.MustParseAddr("151.101.0.223"), 443, 9); d.Allowed || d.Reason != "internet-disabled" {
		t.Errorf("without domains: %+v", d)
	}
}

func TestDomainAnswersMustPassTheDestinationChecks(t *testing.T) {
	compiled, err := Compile(domainPolicy(false, Domain{"pypi.org", 443}))
	if err != nil {
		t.Fatal(err)
	}
	for address, want := range map[string]bool{
		"151.101.0.223":        true,
		"192.168.1.8":          false, // a LAN
		"10.0.0.1":             false,
		"127.0.0.1":            false, // the host
		"203.0.113.5":          false, // a host prefix
		"8.8.8.8":              false, // prohibited
		"192.0.2.20":           false, // the broker alias
		"169.254.1.1":          false,
		"0.0.0.0":              false,
		"224.0.0.1":            false,
		"2606:4700::1":         false, // IPv6
		"::ffff:151.101.0.223": true,
	} {
		if got := compiled.DomainAddressAllowed(netip.MustParseAddr(address)); got != want {
			t.Errorf("%s allowed=%v, want %v", address, got, want)
		}
	}
}
