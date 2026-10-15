package session

import (
	"context"
	"io"
	"net"
	"os"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// S01G: a TCP connect beyond the pending-dial limit waits for a slot, in
// arrival order, instead of being refused. Past the wait its SYN is dropped
// without an RST, and the guest's retransmission gets the next free slot.

// gateDialer holds every dial until the test releases it, and records how
// many were in progress at once.
type gateDialer struct {
	mu           sync.Mutex
	active, peak int
	release      chan struct{}
}

func (d *gateDialer) DialContext(ctx context.Context, _, _ string) (net.Conn, error) {
	d.mu.Lock()
	d.active++
	d.peak = max(d.peak, d.active)
	d.mu.Unlock()
	defer func() { d.mu.Lock(); d.active--; d.mu.Unlock() }()
	select {
	case <-d.release:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	local, remote := net.Pipe()
	go func() { _, _ = io.Copy(remote, remote) }()
	return local, nil
}

func (d *gateDialer) state() (active, peak int) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.active, d.peak
}

type dialHarness struct {
	session *Session
	guest   *stack.Stack
	events  *eventLog
	control io.Closer
	done    chan error
}

// startDialSession: a session with internet and 2 pending-dial slots, whose
// connects beyond them wait up to wait.
func startDialSession(t *testing.T, dialer Dialer, wait time.Duration) *dialHarness {
	t.Helper()
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: true, GuestAddress: testGuestIP, GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: testGatewayIP, GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 16,
		MaxPendingDials: 2, MaxDNSAnswers: 4,
	})
	if err != nil {
		t.Fatal(err)
	}
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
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
	session, err := New(compiled, helperConn, events, dialer)
	if err != nil {
		t.Fatal(err)
	}
	session.dialWait = wait
	control, closeControl := io.Pipe()
	h := &dialHarness{session: session, events: events, control: closeControl, done: make(chan error, 1)}
	go func() { h.done <- session.Run(control) }()
	t.Cleanup(func() { _ = closeControl.Close(); <-h.done; h.done <- nil; endStack(session) })
	events.waitFor(t, "ready", 1)
	h.guest = guestStack(t, guestConn)
	h.guest.SetRouteTable(append(h.guest.GetRouteTable(), tcpip.Route{
		Destination: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{0, 0, 0, 0}), PrefixLen: 0}.Subnet(),
		Gateway:     tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}))
	return h
}

// connect opens a guest connection to the internet and checks it echoes.
func (h *dialHarness) connect(results chan<- error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*generous)
	defer cancel()
	conn, err := gonet.DialContextTCP(ctx, h.guest,
		tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{1, 1, 1, 10}), Port: 443}, ipv4.ProtocolNumber)
	if err == nil {
		_ = conn.SetDeadline(time.Now().Add(generous))
		if _, err = conn.Write([]byte("x")); err == nil {
			_, err = io.ReadFull(conn, make([]byte, 1))
		}
		_ = conn.Close()
	}
	results <- err
}

func waitUntil(t *testing.T, what string, done func() bool) {
	t.Helper()
	for deadline := time.Now().Add(generous); time.Now().Before(deadline); {
		if done() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting until %s", what)
}

func TestConnectsBeyondThePendingDialLimitWaitForASlot(t *testing.T) {
	dialer := &gateDialer{release: make(chan struct{})}
	h := startDialSession(t, dialer, generous)
	results := make(chan error, 6)
	for range 6 {
		go h.connect(results)
	}
	waitUntil(t, "two dials hold both slots and the other four connects arrive", func() bool {
		active, _ := dialer.state()
		return active == 2 && int(h.session.dialWaiters.Load())+len(results) == 4
	})
	if len(results) > 0 {
		t.Fatalf("a connect beyond the limit ended at once: %v\n%s", <-results, h.events.String())
	}
	for range 6 { // one dial at a time; the session lets no more than 2 start
		dialer.release <- struct{}{}
	}
	for i := range 6 {
		if err := <-results; err != nil {
			t.Fatalf("connect %d: %v\n%s", i, err, h.events.String())
		}
	}
	if _, peak := dialer.state(); peak != 2 {
		t.Fatalf("%d dials in progress at once, want the limit of 2", peak)
	}
	if denied := h.events.kinds("flow-denied"); len(denied) != 0 {
		t.Fatalf("a waiting connect was denied: %v", denied)
	}
	if n := h.session.dialWaiters.Load(); n != 0 {
		t.Fatalf("%d waiters remain", n)
	}
}

func TestAConnectPastTheWaitIsDroppedNotRefused(t *testing.T) {
	dialer := &gateDialer{release: make(chan struct{})}
	h := startDialSession(t, dialer, 300*time.Millisecond)
	holders := make(chan error, 2)
	go h.connect(holders)
	go h.connect(holders)
	waitUntil(t, "two dials hold both slots", func() bool { active, _ := dialer.state(); return active == 2 })
	third := make(chan error, 1)
	go h.connect(third)
	denied := h.events.waitFor(t, "flow-denied", 1)[0]
	if denied["reason"] != "pending-dial-limit" || denied["protocol"] != "tcp" {
		t.Fatalf("flow-denied %v", denied)
	}
	// No RST: the guest's connect is still trying (retransmitting its SYN).
	select {
	case err := <-third:
		t.Fatalf("the connect ended after its SYN was dropped (%v); it must retransmit", err)
	case <-time.After(500 * time.Millisecond):
	}
	for range 3 { // the two holders, then the third's retransmitted SYN
		dialer.release <- struct{}{}
	}
	for _, results := range []chan error{holders, holders, third} {
		if err := <-results; err != nil {
			t.Fatalf("connect: %v\n%s", err, h.events.String())
		}
	}
}

func TestAWaitingConnectEndsWithTheSession(t *testing.T) {
	dialer := &gateDialer{release: make(chan struct{})}
	h := startDialSession(t, dialer, generous)
	results := make(chan error, 3)
	for range 3 {
		go h.connect(results)
	}
	waitUntil(t, "two dials hold both slots and a third connect arrives", func() bool {
		active, _ := dialer.state()
		return active == 2 && int(h.session.dialWaiters.Load())+len(results) == 1
	})
	if len(results) > 0 {
		t.Fatalf("the third connect ended at once: %v", <-results)
	}
	_ = h.control.Close()
	select {
	case err := <-h.done:
		h.done <- err
	case <-time.After(generous):
		t.Fatal("the session did not end with a connect waiting")
	}
	waitUntil(t, "the waiter has left", func() bool { return h.session.dialWaiters.Load() == 0 })
}
