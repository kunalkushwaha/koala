package session

import (
	"bufio"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// W19A: domain grants. With the internet off, the helper resolves only
// granted names, holds the public addresses they resolved to, and lets a TCP
// connection through only when its first bytes name a granted host (TLS
// server name or HTTP Host) that resolved to the connection's address.
const (
	domainHold       = 10 * time.Minute
	maxHeldAddresses = 4096
	domainPeekLimit  = 16 << 10
)

// domainPeekTimeout bounds the first-bytes read; a variable for tests.
var domainPeekTimeout = 5 * time.Second

// domainHolds links addresses to the granted names that resolved to them,
// each until an expiry. The zero value is ready to use.
type domainHolds struct {
	mu     sync.Mutex
	now    func() time.Time
	byAddr map[netip.Addr]map[string]time.Time
}

func (h *domainHolds) clock() time.Time {
	if h.now != nil {
		return h.now()
	}
	return time.Now()
}

// hold links address to name for domainHold from now. At most
// maxHeldAddresses are held: the address whose latest expiry is oldest goes.
func (h *domainHolds) hold(address netip.Addr, name string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.clock()
	if h.byAddr == nil {
		h.byAddr = map[netip.Addr]map[string]time.Time{}
	}
	names, ok := h.byAddr[address]
	if !ok {
		h.prune(now)
		if len(h.byAddr) >= maxHeldAddresses {
			var oldest netip.Addr
			var oldestAt time.Time
			for candidate, held := range h.byAddr {
				latest := latestExpiry(held)
				if !oldest.IsValid() || latest.Before(oldestAt) {
					oldest, oldestAt = candidate, latest
				}
			}
			delete(h.byAddr, oldest)
		}
		names = map[string]time.Time{}
		h.byAddr[address] = names
	}
	names[name] = now.Add(domainHold)
}

func latestExpiry(names map[string]time.Time) time.Time {
	var latest time.Time
	for _, expiry := range names {
		if expiry.After(latest) {
			latest = expiry
		}
	}
	return latest
}

func (h *domainHolds) prune(now time.Time) {
	for address, names := range h.byAddr {
		for name, expiry := range names {
			if !now.Before(expiry) {
				delete(names, name)
			}
		}
		if len(names) == 0 {
			delete(h.byAddr, address)
		}
	}
}

// held reports whether address is held for name ("" for any name).
func (h *domainHolds) held(address netip.Addr, name string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.clock()
	for heldName, expiry := range h.byAddr[address] {
		if now.Before(expiry) && (name == "" || heldName == name) {
			return true
		}
	}
	return false
}

func (h *domainHolds) count() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.byAddr)
}

var errPeekLimit = errors.New("domain peek limit")

// recordingConn reads from the guest and records what it reads, up to
// limit bytes; writes are discarded and Close does nothing, so nothing a
// parser does reaches the guest.
type recordingConn struct {
	net.Conn
	recorded []byte
	limit    int
	over     bool
	timedOut bool
}

func (r *recordingConn) Read(p []byte) (int, error) {
	room := r.limit - len(r.recorded)
	if room <= 0 {
		r.over = true
		return 0, errPeekLimit
	}
	if len(p) > room {
		p = p[:room]
	}
	n, err := r.Conn.Read(p)
	r.recorded = append(r.recorded, p[:n]...)
	var timeout net.Error
	if errors.As(err, &timeout) && timeout.Timeout() {
		r.timedOut = true
	}
	return n, err
}

func (r *recordingConn) Write(p []byte) (int, error) { return len(p), nil }
func (r *recordingConn) Close() error                { return nil }

// prefixConn serves prefix before reading on.
type prefixConn struct {
	net.Conn
	prefix []byte
}

func (p *prefixConn) Read(b []byte) (int, error) {
	if len(p.prefix) > 0 {
		n := copy(b, p.prefix)
		p.prefix = p.prefix[n:]
		return n, nil
	}
	return p.Conn.Read(b)
}

var errHelloRead = errors.New("client hello read")

// readDomainName reads the first bytes of a guest connection, within
// domainPeekTimeout and domainPeekLimit, and returns the host name they
// name (a TLS ClientHello's server name, else an HTTP request's Host),
// every byte read, and a refusal reason ("" when a name was found).
func readDomainName(guest net.Conn) (string, []byte, string) {
	_ = guest.SetReadDeadline(time.Now().Add(domainPeekTimeout))
	defer func() { _ = guest.SetReadDeadline(time.Time{}) }()
	recorder := &recordingConn{Conn: guest, limit: domainPeekLimit}
	name, reason := domainNameFrom(recorder)
	return name, recorder.recorded, reason
}

// domainNameFrom parses what recorder reads; see readDomainName.
func domainNameFrom(recorder *recordingConn) (string, string) {
	failure := func(fallback string) string {
		switch {
		case recorder.over:
			return "domain-peek-limit"
		case recorder.timedOut:
			return "domain-peek-timeout"
		}
		return fallback
	}
	first := make([]byte, 1)
	if _, err := io.ReadFull(recorder, first); err != nil {
		return "", failure("domain-unknown-protocol")
	}
	source := &prefixConn{Conn: recorder, prefix: first}
	if first[0] == 0x16 { // a TLS handshake record
		var serverName string
		saw := false
		config := &tls.Config{GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			serverName, saw = hello.ServerName, true
			return nil, errHelloRead
		}}
		_ = tls.Server(source, config).Handshake()
		if !saw {
			return "", failure("domain-unknown-protocol")
		}
		if serverName == "" {
			return "", "domain-no-name"
		}
		return serverName, ""
	}
	request, err := http.ReadRequest(bufio.NewReaderSize(source, 4096))
	if err != nil {
		return "", failure("domain-unknown-protocol")
	}
	// Only an origin-form request (GET /path): an absolute-form or CONNECT
	// request line names a host Go reports instead of the Host header,
	// which a server may route by (domain fronting).
	if request.URL == nil || request.URL.Host != "" || request.Method == http.MethodConnect {
		return "", "domain-absolute-form"
	}
	host := request.Host
	if strings.Contains(host, ":") {
		if split, _, err := net.SplitHostPort(host); err == nil {
			host = split
		}
	}
	if host == "" {
		return "", "domain-no-name"
	}
	if _, err := netip.ParseAddr(strings.Trim(host, "[]")); err == nil {
		return "", "domain-ip-literal"
	}
	return host, ""
}

// lateCloser closes what it holds; one added after Close is closed at once.
type lateCloser struct {
	mu      sync.Mutex
	closed  bool
	closers []io.Closer
}

func (l *lateCloser) add(closer io.Closer) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		_ = closer.Close()
		return false
	}
	l.closers = append(l.closers, closer)
	return true
}

func (l *lateCloser) Close() error {
	l.mu.Lock()
	closers := l.closers
	l.closed, l.closers = true, nil
	l.mu.Unlock()
	for _, closer := range closers {
		_ = closer.Close()
	}
	return nil
}

// forwardDomain finishes a domain-candidate TCP connection (W19A). The
// caller holds a pending-dial slot; this releases it.
func (s *Session) forwardDomain(request *tcp.ForwarderRequest, final netip.Addr, port uint16) {
	released := false
	release := func() {
		if !released {
			released = true
			s.endDial()
		}
	}
	defer release()
	read := 0
	decide := func(allowed bool, reason, name string) {
		s.events.emit("dial-decision", map[string]any{"allowed": allowed, "reason": reason, "protocol": "tcp",
			"finalAddress": final.String(), "port": port, "name": name, "bytes": read})
	}
	if !s.domainHolds.held(final, "") {
		decide(false, "domain-unresolved", "")
		request.Complete(true)
		return
	}
	var wq waiter.Queue
	endpoint, terr := request.CreateEndpoint(&wq)
	request.Complete(terr != nil)
	if terr != nil {
		return
	}
	guest := gonet.NewTCPConn(&wq, endpoint)
	// The connection counts as a flow from here, so the active-flow limit
	// bounds connections being read, and closing the session closes them.
	closer := &lateCloser{closers: []io.Closer{guest}}
	flowID, err := s.flows.add(closer)
	if err != nil {
		s.events.emit("flow-denied", map[string]any{"protocol": "tcp", "reason": "active-flow-limit"})
		_ = guest.Close()
		return
	}
	defer s.flows.remove(flowID)
	raw, recorded, reason := readDomainName(guest)
	read = len(recorded)
	name := ""
	if reason == "" {
		name = policy.NormalizeDomainName(raw)
		switch {
		case name == "":
			reason = "domain-no-name"
		case !s.policy.DomainGranted(name, port):
			reason = "domain-name-not-granted"
		case !s.domainHolds.held(final, name):
			reason = "domain-address-mismatch"
		}
	}
	if reason != "" {
		// Only a name that passed normalization is reported: the guest
		// chooses it.
		decide(false, reason, name)
		_ = guest.Close()
		return
	}
	outbound, err := s.dialer.DialContext(s.ctx, "tcp4", net.JoinHostPort(final.String(), fmt.Sprint(port)))
	release()
	if err != nil {
		s.events.emit("dial-failure", map[string]any{"protocol": "tcp", "address": final.String(), "port": port,
			"name": name, "error": err.Error()})
		_ = guest.Close()
		return
	}
	if !closer.add(outbound) {
		_ = guest.Close()
		return
	}
	decide(true, "domain-grant", name)
	if _, err := outbound.Write(recorded); err != nil {
		_ = closer.Close()
		return
	}
	s.events.emit("flow-open", map[string]any{"id": flowID, "protocol": "tcp", "address": final.String(),
		"port": port, "name": name})
	proxyStream(guest, outbound)
	s.events.emit("flow-close", map[string]any{"id": flowID})
}
