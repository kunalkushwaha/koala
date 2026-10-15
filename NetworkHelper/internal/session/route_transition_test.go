package session

import (
	"context"
	"encoding/json"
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
)

// S01C1 AC2: a route change reclassifies egress on the real session path.
// Suspend closes the active flow and blocks dials; a resume at a newer
// revision applies the new prohibited set to new dials only after its
// acknowledgement; a later revision may lift it again. The user policy (and
// so its digest) never changes.

type echoDialer struct {
	mu    sync.Mutex
	dials int
}

func (d *echoDialer) DialContext(_ context.Context, _, _ string) (net.Conn, error) {
	d.mu.Lock()
	d.dials++
	d.mu.Unlock()
	local, remote := net.Pipe()
	go func() { _, _ = io.Copy(remote, remote) }()
	return local, nil
}

func (d *echoDialer) count() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.dials
}

func TestRouteTransitionsReclassifyEgressFailClosed(t *testing.T) {
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: true, GuestAddress: testGuestIP, GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: testGatewayIP, GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 8,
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
	dialer := &echoDialer{}
	session, err := New(compiled, helperConn, events, dialer)
	if err != nil {
		t.Fatal(err)
	}
	digest := session.policy.Digest()
	control, controlWriter := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- session.Run(control) }()
	t.Cleanup(func() { _ = controlWriter.Close(); <-done; endStack(session) })
	events.waitFor(t, "ready", 1)

	guest := guestStack(t, guestConn)
	gateway := tcpip.AddrFrom4([4]byte{192, 168, 127, 1})
	routes := guest.GetRouteTable()
	guest.SetRouteTable(append(routes, tcpip.Route{
		Destination: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{0, 0, 0, 0}), PrefixLen: 0}.Subnet(),
		Gateway:     gateway, NIC: 1}))
	target := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{1, 1, 1, 10}), Port: 443}

	// S01E: a dial that must work gets the generous limit (the first one
	// resolves ARP, which can take seconds under -race); one that must fail
	// is given 2 s.
	const works, fails = generous, 2 * time.Second
	dialFor := func(limit time.Duration) (net.Conn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), limit)
		defer cancel()
		return gonet.DialContextTCP(ctx, guest, target, ipv4.ProtocolNumber)
	}
	echoFor := func(conn net.Conn, limit time.Duration) bool {
		_ = conn.SetDeadline(time.Now().Add(limit))
		if _, err := conn.Write([]byte("ping")); err != nil {
			return false
		}
		reply := make([]byte, 4)
		_, err := io.ReadFull(conn, reply)
		return err == nil && string(reply) == "ping"
	}
	send := func(message map[string]any) {
		encoded, _ := json.Marshal(message)
		if _, err := controlWriter.Write(append(encoded, '\n')); err != nil {
			t.Fatal(err)
		}
	}
	resume := func(revision uint64, prohibited []string) {
		send(map[string]any{"type": "resume", "routeRevision": revision, "policyDigest": digest,
			"prohibitedPrefixes": prohibited, "protectedPrefixes": []string{"192.168.127.0/24"},
			"hostPrefixes": []string{}})
	}

	dial := func() (net.Conn, error) { return dialFor(fails) }
	echo := func(conn net.Conn) bool { return echoFor(conn, fails) }

	// Revision 1: the address is internet; the flow works.
	active, err := dialFor(works)
	if err != nil || !echoFor(active, works) {
		t.Fatalf("revision 1 flow: %v\n%s", err, events.String())
	}

	// Uncertainty: suspend closes the active flow and blocks new dials.
	send(map[string]any{"type": "suspend"})
	suspended := events.waitFor(t, "suspended", 1)[0]
	if closed, _ := suspended["flowsClosed"].(float64); closed < 1 {
		t.Fatalf("suspend closed no flow: %v", suspended)
	}
	if echo(active) {
		t.Fatal("the active flow survived suspension")
	}
	before := dialer.count()
	if conn, err := dial(); err == nil && echo(conn) {
		t.Fatal("a dial succeeded while suspended")
	}

	// Revision 2 newly prohibits the destination's network (a VPN route).
	resume(2, []string{"1.1.1.0/24"})
	events.waitFor(t, "resumed", 1)
	if conn, err := dial(); err == nil && echo(conn) {
		t.Fatal("a dial to a newly prohibited prefix succeeded")
	}
	if dialer.count() != before {
		t.Fatalf("the helper dialed the host while suspended or prohibited: %d -> %d", before, dialer.count())
	}

	// Revision 3 lifts the prohibition: new connections work again.
	send(map[string]any{"type": "suspend"})
	events.waitFor(t, "suspended", 2)
	resume(3, []string{})
	events.waitFor(t, "resumed", 2)
	reopened, err := dialFor(works)
	if err != nil || !echoFor(reopened, works) {
		t.Fatalf("revision 3 flow: %v", err)
	}
	if session.policy.Digest() != digest {
		t.Fatal("a route transition changed the policy digest")
	}
	send(map[string]any{"type": "suspend"})
	events.waitFor(t, "suspended", 3)
	resume(2, []string{})
	// A stale revision ends the session (fail closed): control-failure, closed.
	select {
	case err := <-done:
		done <- err
	case <-time.After(generous):
		t.Fatal("a stale resume revision did not end the session")
	}
	if failures := events.kinds("control-failure"); len(failures) != 1 {
		t.Fatalf("a stale resume was not reported as a control failure:\n%s", events.String())
	}
	if conn, err := dial(); err == nil && echo(conn) {
		t.Fatal("a closed session still forwarded traffic")
	}
}
