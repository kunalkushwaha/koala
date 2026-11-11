package session

import (
	"bytes"
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	mdns "github.com/miekg/dns"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// W19A: domain grants in a session.

var testDomains = []policy.Domain{{Name: "pypi.org", Port: 443}, {Name: "pypi.org", Port: 80},
	{Name: "*.example.com", Port: 443}, {Name: "other.org", Port: 443}}

func domainCompiled(t *testing.T) *policy.Compiled {
	t.Helper()
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: false, GuestAddress: testGuestIP, GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: testGatewayIP, GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 16,
		MaxPendingDials: 4, MaxDNSAnswers: 8, DNSTimeoutMillis: 500, MaxDNSLookups: 4,
		HostPrefixes: []string{"203.0.113.5/32"}, Domains: testDomains,
	})
	if err != nil {
		t.Fatal(err)
	}
	return compiled
}

// byName answers each name with its own addresses.
type byName struct {
	mu    sync.Mutex
	calls []string
	table map[string][]netip.Addr
}

func (r *byName) LookupNetIP(_ context.Context, _, host string) ([]netip.Addr, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, host)
	if answers, ok := r.table[strings.TrimSuffix(host, ".")]; ok {
		return answers, nil
	}
	return nil, &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}
}

func addrs(values ...string) []netip.Addr {
	out := make([]netip.Addr, len(values))
	for i, value := range values {
		out[i] = netip.MustParseAddr(value)
	}
	return out
}

func testTable() map[string][]netip.Addr {
	return map[string][]netip.Addr{
		"pypi.org":        addrs("151.101.0.223", "192.168.1.8", "127.0.0.1", "203.0.113.5", "2a04:4e42::223"),
		"a.example.com":   addrs("93.184.215.14"),
		"other.org":       addrs("151.101.64.10"),
		"example.com":     addrs("93.184.215.99"),
		"not-granted.net": addrs("151.101.128.1"),
	}
}

func TestDomainDNSResolvesOnlyGrantedNamesAndHoldsPublicAnswers(t *testing.T) {
	resolver := &byName{table: testTable()}
	var events bytes.Buffer
	s := &Session{policy: domainCompiled(t), events: &eventSink{w: &events}, resolver: resolver,
		dnsSlots: make(chan struct{}, 4), ctx: context.Background()}

	answer := ask(s, "PyPI.org.", mdns.TypeA, nil)
	if answer == nil || answer.Rcode != mdns.RcodeSuccess || len(answer.Answer) != 1 ||
		answer.Answer[0].(*mdns.A).A.String() != "151.101.0.223" {
		t.Fatalf("pypi.org A = %v", answer)
	}
	if !strings.Contains(events.String(), `"reason":"domain-grant"`) || !strings.Contains(events.String(), `"filtered":4`) {
		t.Fatalf("event: %s", events.String())
	}
	if !s.domainHolds.held(netip.MustParseAddr("151.101.0.223"), "pypi.org") {
		t.Fatal("the public answer is not held")
	}
	for _, dropped := range []string{"192.168.1.8", "127.0.0.1", "203.0.113.5"} {
		if s.domainHolds.held(netip.MustParseAddr(dropped), "") {
			t.Fatalf("%s is held", dropped)
		}
	}
	// A wildcard subdomain is resolved; the bare domain and other names are not.
	if a := ask(s, "a.example.com.", mdns.TypeA, nil); a == nil || len(a.Answer) != 1 {
		t.Fatalf("a.example.com = %v", a)
	}
	before := len(resolver.calls)
	for _, name := range []string{"example.com.", "not-granted.net.", "pypi.org.evil.net.", "1.2.3.4."} {
		if a := ask(s, name, mdns.TypeA, nil); a == nil || a.Rcode != mdns.RcodeRefused {
			t.Fatalf("%s = %v, want refused", name, a)
		}
	}
	if len(resolver.calls) != before {
		t.Fatalf("names not granted reached the resolver: %v", resolver.calls[before:])
	}
	if a := ask(s, "pypi.org.", mdns.TypeAAAA, nil); a == nil || a.Rcode != mdns.RcodeSuccess || len(a.Answer) != 0 {
		t.Fatalf("AAAA = %v, want empty success", a)
	}
	if a := ask(s, "pypi.org.", mdns.TypeTXT, nil); a == nil || a.Rcode != mdns.RcodeRefused {
		t.Fatalf("TXT = %v, want refused", a)
	}
	if a := ask(s, "missing.example.com.", mdns.TypeA, nil); a == nil || a.Rcode != mdns.RcodeNameError {
		t.Fatalf("a granted name that doesn't exist = %v", a)
	}
}

func TestDomainHoldsExpireAndAreBounded(t *testing.T) {
	now := time.Unix(1000, 0)
	holds := domainHolds{now: func() time.Time { return now }}
	address := netip.MustParseAddr("151.101.0.223")
	holds.hold(address, "pypi.org")
	if !holds.held(address, "pypi.org") || !holds.held(address, "") || holds.held(address, "other.org") {
		t.Fatal("hold")
	}
	now = now.Add(domainHold - time.Second)
	holds.hold(address, "pypi.org") // a new answer renews it
	now = now.Add(domainHold - time.Second)
	if !holds.held(address, "pypi.org") {
		t.Fatal("renewed hold expired early")
	}
	now = now.Add(2 * time.Second)
	if holds.held(address, "pypi.org") {
		t.Fatal("hold outlived its expiry")
	}
	for i := 0; i < maxHeldAddresses+50; i++ {
		now = now.Add(time.Millisecond)
		holds.hold(netip.AddrFrom4([4]byte{100, byte(i >> 16), byte(i >> 8), byte(i)}), "pypi.org")
	}
	if holds.count() != maxHeldAddresses {
		t.Fatalf("held %d addresses, want %d", holds.count(), maxHeldAddresses)
	}
	if holds.held(netip.AddrFrom4([4]byte{100, 0, 0, 0}), "") {
		t.Fatal("the oldest address was not the one dropped")
	}
	newest := maxHeldAddresses + 49
	if !holds.held(netip.AddrFrom4([4]byte{100, byte(newest >> 16), byte(newest >> 8), byte(newest)}), "") {
		t.Fatal("the newest address was dropped")
	}
}

// upstream records every dial and what each dialed connection receives.
type upstream struct {
	mu       sync.Mutex
	dials    []string
	received []*bytes.Buffer
}

func (u *upstream) DialContext(_ context.Context, _, address string) (net.Conn, error) {
	local, remote := net.Pipe()
	buffer := &bytes.Buffer{}
	u.mu.Lock()
	u.dials = append(u.dials, address)
	u.received = append(u.received, buffer)
	u.mu.Unlock()
	go func() {
		chunk := make([]byte, 4096)
		for {
			n, err := remote.Read(chunk)
			u.mu.Lock()
			buffer.Write(chunk[:n])
			u.mu.Unlock()
			if err != nil {
				return
			}
		}
	}()
	return local, nil
}

func (u *upstream) snapshot() ([]string, [][]byte) {
	u.mu.Lock()
	defer u.mu.Unlock()
	data := make([][]byte, len(u.received))
	for i, buffer := range u.received {
		data[i] = append([]byte(nil), buffer.Bytes()...)
	}
	return append([]string(nil), u.dials...), data
}

type domainHarness struct {
	session  *Session
	guest    *stack.Stack
	events   *eventLog
	upstream *upstream
}

func startDomainSession(t *testing.T) *domainHarness {
	t.Helper()
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	// As the manager sizes the packet socket: macOS's 4 KiB default drops
	// frames under a burst, and these tests send 16 KiB at once.
	for _, fd := range pair {
		for _, option := range []int{syscall.SO_SNDBUF, syscall.SO_RCVBUF} {
			if err := syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, option, 1<<20); err != nil {
				t.Fatal(err)
			}
		}
	}
	helperConn, err := net.FileConn(os.NewFile(uintptr(pair[0]), "helper"))
	if err != nil {
		t.Fatal(err)
	}
	guestConn, err := net.FileConn(os.NewFile(uintptr(pair[1]), "guest"))
	if err != nil {
		t.Fatal(err)
	}
	events := &eventLog{}
	up := &upstream{}
	session, err := New(domainCompiled(t), helperConn, events, up)
	if err != nil {
		t.Fatal(err)
	}
	session.resolver = &byName{table: testTable()}
	control, closeControl := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- session.Run(control) }()
	t.Cleanup(func() { _ = closeControl.Close(); <-done; endStack(session) })
	events.waitFor(t, "ready", 1)
	h := &domainHarness{session: session, events: events, upstream: up}
	h.guest = guestStack(t, guestConn)
	h.guest.SetRouteTable(append(h.guest.GetRouteTable(), tcpip.Route{
		Destination: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{0, 0, 0, 0}), PrefixLen: 0}.Subnet(),
		Gateway:     tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}))
	// The guest's lookups, as its resolver would make them.
	for _, name := range []string{"pypi.org.", "a.example.com.", "other.org."} {
		if a := ask(session, name, mdns.TypeA, nil); a == nil || a.Rcode != mdns.RcodeSuccess {
			t.Fatalf("lookup %s: %v", name, a)
		}
	}
	return h
}

// open connects the guest to address:port, runs send on the connection, and
// reports whether the helper kept it open (the peer didn't close it).
func (h *domainHarness) open(t *testing.T, address string, port uint16, send func(net.Conn)) (connected bool) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), generous)
	defer cancel()
	ip := netip.MustParseAddr(address).As4()
	conn, err := gonet.DialContextTCP(ctx, h.guest, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(ip), Port: port},
		ipv4.ProtocolNumber)
	if err != nil {
		return false
	}
	defer conn.Close()
	send(conn)
	return true
}

// clientHello sends a real TLS ClientHello for serverName ("" sends none)
// and returns the bytes the guest wrote.
func clientHello(serverName string) func(net.Conn) []byte {
	return func(conn net.Conn) []byte {
		recorder := &writeRecorder{Conn: conn}
		_ = conn.SetDeadline(time.Now().Add(time.Second))
		config := &tls.Config{ServerName: serverName, InsecureSkipVerify: true}
		if serverName == "" {
			config.ServerName = ""
		}
		_ = tls.Client(recorder, config).Handshake()
		return recorder.bytes()
	}
}

// sendThenWait writes data in the background and returns when the helper
// closes the connection (or after generous).
func sendThenWait(data string) func(net.Conn) {
	return func(conn net.Conn) {
		go func() { _, _ = conn.Write([]byte(data)) }()
		_ = conn.SetReadDeadline(time.Now().Add(generous))
		_, _ = io.Copy(io.Discard, conn)
	}
}

type writeRecorder struct {
	net.Conn
	mu      sync.Mutex
	written []byte
}

func (w *writeRecorder) Write(p []byte) (int, error) {
	w.mu.Lock()
	w.written = append(w.written, p...)
	w.mu.Unlock()
	return w.Conn.Write(p)
}

func (w *writeRecorder) bytes() []byte {
	w.mu.Lock()
	defer w.mu.Unlock()
	return append([]byte(nil), w.written...)
}

func (h *domainHarness) lastDecision(t *testing.T, count int) map[string]any {
	t.Helper()
	var final []map[string]any
	waitUntil(t, "a final domain decision", func() bool {
		final = nil
		for _, event := range h.events.kinds("dial-decision") {
			if reason, _ := event["reason"].(string); reason != policy.DomainCandidate {
				final = append(final, event)
			}
		}
		return len(final) >= count
	})
	return final[count-1]
}

func TestDomainConnectionsAreRelayedOnlyForAGrantedNameAndItsAddress(t *testing.T) {
	h := startDomainSession(t)
	decisions := 0
	expect := func(what, reason string, dialed int) map[string]any {
		t.Helper()
		decisions++
		decision := h.lastDecision(t, decisions)
		if decision["reason"] != reason {
			t.Fatalf("%s: decision %v, want %s", what, decision, reason)
		}
		dials, _ := h.upstream.snapshot()
		if len(dials) != dialed {
			t.Fatalf("%s: %d dials, want %d (%v)", what, len(dials), dialed, dials)
		}
		return decision
	}

	// TLS with a granted SNI, to an address held for it: relayed, byte for byte.
	var sent []byte
	h.open(t, "151.101.0.223", 443, func(conn net.Conn) { sent = clientHello("pypi.org")(conn) })
	decision := expect("granted SNI", "domain-grant", 1)
	if decision["name"] != "pypi.org" || decision["allowed"] != true {
		t.Fatalf("decision %v", decision)
	}
	waitUntil(t, "the ClientHello upstream", func() bool {
		_, data := h.upstream.snapshot()
		return len(data[0]) >= len(sent) && len(sent) > 0
	})
	if dials, data := h.upstream.snapshot(); dials[0] != "151.101.0.223:443" || !bytes.Equal(data[0][:len(sent)], sent) {
		t.Fatalf("upstream got %d bytes at %s; the guest sent %d", len(data[0]), dials[0], len(sent))
	}

	// HTTP with a granted Host (with a port): relayed the same way.
	request := "GET /simple/ HTTP/1.1\r\nHost: PyPI.org:80\r\nUser-Agent: test\r\n\r\n"
	h.open(t, "151.101.0.223", 80, func(conn net.Conn) {
		_, _ = conn.Write([]byte(request))
		time.Sleep(50 * time.Millisecond)
	})
	expect("granted Host", "domain-grant", 2)
	waitUntil(t, "the request upstream", func() bool {
		_, data := h.upstream.snapshot()
		return string(data[1]) == request
	})

	// A wildcard name, at the address it resolved to.
	h.open(t, "93.184.215.14", 443, func(conn net.Conn) { clientHello("a.example.com")(conn) })
	expect("wildcard SNI", "domain-grant", 3)

	// Refusals: the dialer is never called.
	h.open(t, "151.101.0.223", 443, func(conn net.Conn) { clientHello("evil.net")(conn) })
	expect("SNI not granted", "domain-name-not-granted", 3)
	h.open(t, "151.101.0.223", 443, func(conn net.Conn) { clientHello("other.org")(conn) })
	expect("granted SNI on another name's address", "domain-address-mismatch", 3)
	h.open(t, "151.101.64.10", 443, func(conn net.Conn) { clientHello("pypi.org")(conn) })
	expect("granted SNI on other.org's address", "domain-address-mismatch", 3)
	h.open(t, "151.101.0.223", 443, func(conn net.Conn) { clientHello("")(conn) })
	expect("no SNI", "domain-no-name", 3)
	h.open(t, "151.101.0.223", 80, sendThenWait("GET / HTTP/1.1\r\nHost: 151.101.0.223\r\n\r\n"))
	expect("IP literal Host", "domain-ip-literal", 3)
	h.open(t, "151.101.0.223", 80, sendThenWait("GET http://pypi.org/ HTTP/1.1\r\nHost: evil.net\r\n\r\n"))
	expect("absolute-form request", "domain-absolute-form", 3)
	h.open(t, "151.101.0.223", 80, sendThenWait("CONNECT pypi.org:80 HTTP/1.1\r\nHost: pypi.org:80\r\n\r\n"))
	expect("CONNECT", "domain-absolute-form", 3)
	h.open(t, "151.101.0.223", 80, sendThenWait("SSH-2.0-OpenSSH_9.6\r\n"))
	expect("neither TLS nor HTTP", "domain-unknown-protocol", 3)
	h.open(t, "151.101.0.223", 80,
		sendThenWait("GET / HTTP/1.1\r\nX-Pad: "+strings.Repeat("a", domainPeekLimit)+"\r\nHost: pypi.org\r\n\r\n"))
	expect("headers past the limit", "domain-peek-limit", 3)

	// An address no granted name resolved to is refused before it is accepted.
	connected := h.open(t, "151.101.128.1", 443, func(conn net.Conn) { clientHello("pypi.org")(conn) })
	if connected {
		t.Fatal("a connection to an address not held was accepted")
	}
	expect("address not held", "domain-unresolved", 3)

	// A port no grant has, and UDP, never become candidates.
	h.open(t, "151.101.0.223", 8443, func(net.Conn) {})
	for _, event := range h.events.kinds("dial-decision") {
		if event["port"] == float64(8443) && (event["allowed"] == true || event["reason"] != "internet-disabled") {
			t.Fatalf("port 8443: %v", event)
		}
	}
	if dials, _ := h.upstream.snapshot(); len(dials) != 3 {
		t.Fatalf("%d dials, want 3", len(dials))
	}
}

func TestDomainConnectionsThatSaySomethingTooLateAreRefused(t *testing.T) {
	previous := domainPeekTimeout
	domainPeekTimeout = 300 * time.Millisecond
	t.Cleanup(func() { domainPeekTimeout = previous })
	h := startDomainSession(t)
	started := time.Now()
	h.open(t, "151.101.0.223", 443, func(conn net.Conn) {
		_ = conn.SetReadDeadline(time.Now().Add(generous))
		_, _ = conn.Read(make([]byte, 1)) // waits until the helper gives up
	})
	decision := h.lastDecision(t, 1)
	if decision["reason"] != "domain-peek-timeout" {
		t.Fatalf("decision %v", decision)
	}
	if elapsed := time.Since(started); elapsed > generous {
		t.Fatalf("took %v", elapsed)
	}
	if dials, _ := h.upstream.snapshot(); len(dials) != 0 {
		t.Fatalf("dialed %v", dials)
	}
}

func TestDomainNameReaderNeverWritesToTheGuest(t *testing.T) {
	// crypto/tls answers a ClientHello it aborts with an alert: the reader
	// must swallow it, whatever the hello says.
	for name, want := range map[string]string{"pypi.org": "", "": "domain-no-name"} {
		guest, helper := net.Pipe()
		go clientHello(name)(guest)
		got, recorded, reason := readDomainName(&readOnlyPipe{Conn: helper})
		if reason != want || got != name || len(recorded) == 0 || recorded[0] != 0x16 {
			t.Fatalf("%q: name %q reason %q, %d bytes", name, got, reason, len(recorded))
		}
		_ = guest.Close()
		_ = helper.Close()
	}
}

// readOnlyPipe fails the test's expectations loudly if anything writes.
type readOnlyPipe struct{ net.Conn }

func (r *readOnlyPipe) Write(p []byte) (int, error) {
	panic(fmt.Sprintf("wrote %d bytes to the guest", len(p)))
}
