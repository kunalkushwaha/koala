package session

import (
	"bytes"
	"context"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	mdns "github.com/miekg/dns"
)

// S01A1: bounded DNS against a fake host resolver.

type fakeResolver struct {
	calls   atomic.Int64
	answers []netip.Addr
	block   bool
	started chan struct{}
}

func (r *fakeResolver) LookupNetIP(ctx context.Context, network, host string) ([]netip.Addr, error) {
	r.calls.Add(1)
	if r.started != nil {
		r.started <- struct{}{}
	}
	if r.block {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	return r.answers, nil
}

func dnsSession(t *testing.T, internet bool, resolver Resolver, slots int) (*Session, *bytes.Buffer) {
	t.Helper()
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: internet, GuestAddress: "192.168.127.2", GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 4,
		MaxDNSAnswers: 8, DNSTimeoutMillis: 150, MaxDNSLookups: slots,
		Aliases: []policy.Alias{{Name: "host-1.koala.internal", GuestAddress: "192.168.127.250", FinalAddress: "127.0.0.1"}},
		Grants:  []policy.Grant{{Kind: "host-service", Protocol: policy.TCP, Address: "127.0.0.1", Port: 8080}},
	})
	if err != nil {
		t.Fatal(err)
	}
	var events bytes.Buffer
	return &Session{policy: compiled, events: &eventSink{w: &events}, resolver: resolver,
		dnsSlots: make(chan struct{}, slots), ctx: context.Background()}, &events
}

func ask(s *Session, name string, qtype uint16, mutate func(*mdns.Msg)) *mdns.Msg {
	request := new(mdns.Msg)
	request.SetQuestion(name, qtype)
	if mutate != nil {
		mutate(request)
	}
	writer := &dnsCaptureWriter{}
	s.handleDNS(writer, request)
	return writer.message
}

func TestInternetOffResolvesAliasesAndNeverCallsTheHost(t *testing.T) {
	resolver := &fakeResolver{answers: []netip.Addr{netip.MustParseAddr("1.2.3.4")}}
	s, _ := dnsSession(t, false, resolver, 4)
	alias := ask(s, "host-1.koala.internal.", mdns.TypeA, nil)
	if alias.Rcode != mdns.RcodeSuccess || len(alias.Answer) != 1 || alias.Answer[0].Header().Ttl != 0 ||
		alias.Answer[0].(*mdns.A).A.String() != "192.168.127.250" {
		t.Fatalf("alias answer: %v", alias)
	}
	if aaaa := ask(s, "HOST-1.koala.internal.", mdns.TypeAAAA, nil); aaaa.Rcode != mdns.RcodeSuccess || len(aaaa.Answer) != 0 {
		t.Fatalf("alias AAAA must be NODATA: %v", aaaa)
	}
	for _, qtype := range []uint16{mdns.TypeA, mdns.TypeAAAA, mdns.TypeTXT, mdns.TypeMX} {
		if r := ask(s, "example.com.", qtype, nil); r.Rcode != mdns.RcodeRefused || len(r.Answer) != 0 {
			t.Fatalf("internet-off %d: %v", qtype, r)
		}
	}
	if resolver.calls.Load() != 0 {
		t.Fatalf("internet off made %d host resolver calls", resolver.calls.Load())
	}
}

func TestInternetOnAnswersAreIPv4OnlyCappedAndUncached(t *testing.T) {
	var flood []netip.Addr
	for i := 0; i < 200; i++ {
		flood = append(flood, netip.AddrFrom4([4]byte{93, 184, byte(i), 1}))
		flood = append(flood, netip.MustParseAddr("2606:4700::1111"))
	}
	flood = append([]netip.Addr{netip.MustParseAddr("::ffff:10.0.0.5")}, flood...) // mapped rebinding target
	s, events := dnsSession(t, true, &fakeResolver{answers: flood}, 4)
	r := ask(s, "example.com.", mdns.TypeA, nil)
	if r.Rcode != mdns.RcodeSuccess || len(r.Answer) != 8 {
		t.Fatalf("answers: %d rcode %d", len(r.Answer), r.Rcode)
	}
	for _, answer := range r.Answer {
		a, ok := answer.(*mdns.A)
		if !ok || a.Hdr.Ttl != 0 || a.A.To4() == nil {
			t.Fatalf("non-IPv4 or cached answer %v", answer)
		}
	}
	// The mapped private address is returned (DNS is discovery only) and is
	// denied at dial time by the policy.
	if r.Answer[0].(*mdns.A).A.String() != "10.0.0.5" {
		t.Fatalf("first answer %v", r.Answer[0])
	}
	if d := s.policy.Authorize(policy.TCP, netip.MustParseAddr("10.0.0.5"), 443, 1); d.Allowed {
		t.Fatalf("rebinding target allowed: %+v", d)
	}
	if aaaa := ask(s, "example.com.", mdns.TypeAAAA, nil); aaaa.Rcode != mdns.RcodeSuccess || len(aaaa.Answer) != 0 {
		t.Fatalf("AAAA must be NODATA: %v", aaaa)
	}
	if !strings.Contains(events.String(), `"filtered":`) {
		t.Fatalf("no filter accounting in events: %s", events.String())
	}
}

func TestLookupsAreBoundedInTimeAndConcurrency(t *testing.T) {
	resolver := &fakeResolver{block: true, started: make(chan struct{}, 4)}
	s, _ := dnsSession(t, true, resolver, 1)
	var wg sync.WaitGroup
	var first *mdns.Msg
	wg.Add(1)
	started := time.Now()
	go func() { defer wg.Done(); first = ask(s, "slow.example.", mdns.TypeA, nil) }()
	<-resolver.started
	second := ask(s, "other.example.", mdns.TypeA, nil)
	if second.Rcode != mdns.RcodeServerFailure {
		t.Fatalf("over the concurrency budget: rcode %d", second.Rcode)
	}
	wg.Wait()
	if first.Rcode != mdns.RcodeServerFailure || time.Since(started) > 2*time.Second {
		t.Fatalf("timeout not bounded: rcode %d after %v", first.Rcode, time.Since(started))
	}
	if resolver.calls.Load() != 1 {
		t.Fatalf("calls %d", resolver.calls.Load())
	}
}

func TestMalformedAndAbusiveQueriesAreRefused(t *testing.T) {
	resolver := &fakeResolver{answers: []netip.Addr{netip.MustParseAddr("1.2.3.4")}}
	s, _ := dnsSession(t, true, resolver, 4)
	cases := map[string]func(*mdns.Msg){
		"two questions": func(m *mdns.Msg) {
			m.Question = append(m.Question, mdns.Question{Name: "b.example.", Qtype: mdns.TypeA, Qclass: mdns.ClassINET})
		},
		"chaos class":   func(m *mdns.Msg) { m.Question[0].Qclass = mdns.ClassCHAOS },
		"update opcode": func(m *mdns.Msg) { m.Opcode = mdns.OpcodeUpdate },
		"long name":     func(m *mdns.Msg) { m.Question[0].Name = strings.Repeat("a", 300) + "." },
		"any type":      func(m *mdns.Msg) { m.Question[0].Qtype = mdns.TypeANY },
	}
	for name, mutate := range cases {
		if r := ask(s, "example.com.", mdns.TypeA, mutate); r.Rcode != mdns.RcodeRefused || len(r.Answer) != 0 {
			t.Errorf("%s: rcode %d answers %d", name, r.Rcode, len(r.Answer))
		}
	}
	// EDNS with a huge advertised size is answered within the bound.
	r := ask(s, "example.com.", mdns.TypeA, func(m *mdns.Msg) { m.SetEdns0(65535, true) })
	if r.Rcode != mdns.RcodeSuccess || r.Len() > 1232 {
		t.Fatalf("EDNS response %d bytes rcode %d", r.Len(), r.Rcode)
	}
	if resolver.calls.Load() != 1 {
		t.Fatalf("refused queries reached the resolver: %d calls", resolver.calls.Load())
	}
}
