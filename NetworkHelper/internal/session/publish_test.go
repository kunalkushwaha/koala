package session

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// S01B1: published listeners in front of a real guest TCP/IP stack. The
// guest is a gVisor stack whose frames cross the same unixgram packet
// socket a VM uses; the host side uses real kernel sockets.

const (
	testGuestIP   = "192.168.127.2"
	testGatewayIP = "192.168.127.1"
)

type eventLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *eventLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

func (l *eventLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.String()
}

func (l *eventLog) kinds(kind string) []map[string]any {
	var result []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(l.String()), "\n") {
		var event map[string]any
		if json.Unmarshal([]byte(line), &event) == nil && event["kind"] == kind {
			result = append(result, event)
		}
	}
	return result
}

// generous bounds a wait for something that must happen (S01E). Waits
// poll, so only a failure reaches it; under -race with the packages run in
// parallel, a first exchange with the guest has taken over 5 s. A check that
// something must not happen keeps its own short window.
const generous = 20 * time.Second

func (l *eventLog) waitFor(t *testing.T, kind string, count int) []map[string]any {
	t.Helper()
	deadline := time.Now().Add(generous)
	for time.Now().Before(deadline) {
		if events := l.kinds(kind); len(events) >= count {
			return events
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("fewer than %d %s events:\n%s", count, kind, l.String())
	return nil
}

func publishPolicy(publish []policy.Publish, flows, pending int) policy.Policy {
	return policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: false, GuestAddress: testGuestIP, GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: testGatewayIP, GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: flows,
		MaxPendingDials: pending, MaxDNSAnswers: 4, Publish: publish,
	}
}

// guestStack runs a gVisor stack as the guest at 192.168.127.2 behind conn.
func guestStack(t *testing.T, conn net.Conn) *stack.Stack {
	t.Helper()
	link := channel.New(512, 1500, tcpip.LinkAddress([]byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee}))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if err := s.CreateNIC(1, ethernet.New(link)); err != nil {
		t.Fatal(err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}), PrefixLen: 24}},
		stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	subnet := tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{192, 168, 127, 0}), PrefixLen: 24}.Subnet()
	s.SetRouteTable([]tcpip.Route{{Destination: subnet, NIC: 1}})
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		for {
			packet := link.ReadContext(ctx)
			if packet == nil {
				return
			}
			view := packet.ToView()
			_, err := conn.Write(view.AsSlice())
			view.Release()
			packet.DecRef()
			if err != nil {
				return
			}
		}
	}()
	go func() {
		frame := make([]byte, 2048)
		for {
			n, err := conn.Read(frame)
			if err != nil {
				return
			}
			packet := stack.NewPacketBuffer(stack.PacketBufferOptions{
				Payload: buffer.MakeWithData(append([]byte(nil), frame[:n]...))})
			link.InjectInbound(0, packet)
			packet.DecRef()
		}
	}()
	t.Cleanup(func() { cancel(); s.Close() })
	return s
}

type harness struct {
	session *Session
	guest   *stack.Stack
	events  *eventLog
	control io.Closer
	done    chan error
	raw     net.Conn // the guest end of the packet socket
}

// startPublished's UDP mappings outlive any test that doesn't test their
// expiry (S01E): under -race a first reply can take over a second.
func startPublished(t *testing.T, publish []policy.Publish, flows, pending int) *harness {
	t.Helper()
	return startPublishedIdle(t, publish, flows, pending, 30*time.Second)
}

func startPublishedIdle(t *testing.T, publish []policy.Publish, flows, pending int, idle time.Duration) *harness {
	t.Helper()
	compiled, err := policy.Compile(publishPolicy(publish, flows, pending))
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
	session, err := New(compiled, helperConn, events, &recordingDialer{})
	if err != nil {
		t.Fatal(err)
	}
	session.udpIdle = idle
	control, closeControl := io.Pipe()
	h := &harness{session: session, guest: guestStack(t, guestConn), events: events,
		control: closeControl, done: make(chan error, 1), raw: guestConn}
	go func() { h.done <- session.Run(control) }()
	t.Cleanup(h.stop)
	events.waitFor(t, "ready", 1)
	return h
}

func (h *harness) stop() {
	_ = h.control.Close()
	<-h.done
	h.done <- nil
	endStack(h.session)
}

// endStack closes a session's gVisor stack once Run has returned (S01E1).
// The helper process exits with its session, so production never needs it;
// tests run many sessions in one process, and under -race a stack left open
// keeps its TCP processors busy on every CPU, slowing every later test.
func endStack(s *Session) {
	s.stack.Close()
	s.stack.Wait()
}

func (h *harness) port(t *testing.T, index int) int {
	t.Helper()
	ready := h.events.kinds("ready")[0]
	list := ready["published"].([]any)
	return int(list[index].(map[string]any)["hostPort"].(float64))
}

func guestTCPEcho(t *testing.T, s *stack.Stack, port uint16, prefix string) {
	t.Helper()
	listener, err := gonet.ListenTCP(s, tcpip.FullAddress{NIC: 1, Port: port}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				data, _ := io.ReadAll(conn) // read to the client's half-close
				_, _ = conn.Write(append([]byte(prefix), data...))
			}()
		}
	}()
}

type udpEcho struct {
	mu   sync.Mutex
	peer int
}

func (e *udpEcho) lastPeer() int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.peer
}

func guestUDPEcho(t *testing.T, s *stack.Stack, port uint16, prefix string) *udpEcho {
	t.Helper()
	conn, err := gonet.DialUDP(s, &tcpip.FullAddress{NIC: 1, Port: port}, nil, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	echo := &udpEcho{}
	go func() {
		buffer := make([]byte, 2048)
		for {
			n, from, err := conn.ReadFrom(buffer)
			if err != nil {
				return
			}
			echo.mu.Lock()
			echo.peer = from.(*net.UDPAddr).Port
			echo.mu.Unlock()
			_, _ = conn.WriteTo(append([]byte(prefix), buffer[:n]...), from)
		}
	}()
	return echo
}

func TestPublishedTCPReachesOnlyTheDeclaredGuestPortWithHalfClose(t *testing.T) {
	h := startPublished(t, []policy.Publish{
		{Protocol: policy.TCP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 8080},
	}, 8, 4)
	guestTCPEcho(t, h.guest, 8080, "guest-8080:")
	guestTCPEcho(t, h.guest, 9090, "guest-9090:") // listening, never published
	port := h.port(t, 0)
	if port == 0 {
		t.Fatal("ready reported port 0")
	}
	client, err := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = client.Write([]byte("hello"))
	_ = client.(*net.TCPConn).CloseWrite() // the guest replies only after EOF
	_ = client.SetReadDeadline(time.Now().Add(generous))
	reply, err := io.ReadAll(client)
	if err != nil || string(reply) != "guest-8080:hello" {
		t.Fatalf("reply %q err %v", reply, err)
	}
	_ = client.Close()
	open := h.events.waitFor(t, "flow-open", 1)[0]
	if open["direction"] != "inbound" || open["guestPort"].(float64) != 8080 {
		t.Fatalf("flow-open %v", open)
	}
	h.events.waitFor(t, "flow-close", 1)
}

func publishedUDPClient(t *testing.T, port int) *net.UDPConn {
	t.Helper()
	conn, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return conn
}

func TestPublishedUDPMapsEachClient(t *testing.T) {
	h := startPublished(t, []policy.Publish{
		{Protocol: policy.UDP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 5353},
	}, 8, 4)
	guestUDPEcho(t, h.guest, 5353, "g:")
	port := h.port(t, 0)
	clients := []*net.UDPConn{publishedUDPClient(t, port), publishedUDPClient(t, port)}
	buffer := make([]byte, 64)
	for i, client := range clients {
		message := fmt.Sprintf("c%d", i)
		_, _ = client.Write([]byte(message))
		_ = client.SetReadDeadline(time.Now().Add(generous))
		n, err := client.Read(buffer)
		if err != nil || string(buffer[:n]) != "g:"+message {
			t.Fatalf("client %d reply %q err %v", i, buffer[:n], err)
		}
	}
	if opened := len(h.events.kinds("flow-open")); opened != 2 {
		t.Fatalf("expected one mapping per client, got %d", opened)
	}
	if count := h.session.flows.count(); count != 2 {
		t.Fatalf("%d flows, want the two mappings", count)
	}
}

func TestPublishedUDPExpiresIdleMappings(t *testing.T) {
	h := startPublishedIdle(t, []policy.Publish{
		{Protocol: policy.UDP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 5353},
	}, 8, 4, 400*time.Millisecond)
	guestUDPEcho(t, h.guest, 5353, "g:")
	client := publishedUDPClient(t, h.port(t, 0))
	_, _ = client.Write([]byte("c0"))
	h.events.waitFor(t, "flow-open", 1)
	h.events.waitFor(t, "flow-close", 1) // idle in both directions for 400 ms
	if count := h.session.flows.count(); count != 0 {
		t.Fatalf("%d flows remain after expiry", count)
	}
	// After expiry a client simply gets a new mapping. A reply slower than
	// the short idle is dropped with its mapping, so send until one arrives.
	buffer := make([]byte, 64)
	var reply string
	for attempt := 0; attempt < 20 && reply != "g:again"; attempt++ {
		_, _ = client.Write([]byte("again"))
		_ = client.SetReadDeadline(time.Now().Add(time.Second))
		if n, err := client.Read(buffer); err == nil {
			reply = string(buffer[:n])
		}
	}
	if reply != "g:again" {
		t.Fatalf("no reply after expiry (last %q):\n%s", reply, h.events.String())
	}
	if opened := len(h.events.kinds("flow-open")); opened < 2 {
		t.Fatalf("the client reused an expired mapping (%d flow-open)", opened)
	}
}

func TestInboundFlowsShareTheSessionQuota(t *testing.T) {
	h := startPublished(t, []policy.Publish{
		{Protocol: policy.TCP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 7000},
	}, 2, 2)
	// The guest accepts but never answers, so flows stay active.
	listener, err := gonet.ListenTCP(h.guest, tcpip.FullAddress{NIC: 1, Port: 7000}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			defer conn.Close()
		}
	}()
	port := h.port(t, 0)
	var clients []net.Conn
	for i := 0; i < 6; i++ {
		conn, err := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", port))
		if err != nil {
			t.Fatal(err)
		}
		clients = append(clients, conn)
		if i < 2 { // the first two take the quota before the rest arrive
			h.events.waitFor(t, "flow-open", i+1)
		}
	}
	defer func() {
		for _, conn := range clients {
			_ = conn.Close()
		}
	}()
	h.events.waitFor(t, "flow-denied", 4)
	if count := h.session.flows.count(); count != 2 {
		t.Fatalf("active flows %d, want the quota of 2", count)
	}
	if denied := h.events.kinds("flow-denied"); len(denied) != 4 {
		t.Fatalf("expected 4 denials:\n%s", h.events.String())
	}
	// Denied clients see their connection closed.
	_ = clients[5].SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := clients[5].Read(make([]byte, 1)); err == nil {
		t.Fatal("a denied client could read")
	}
}

func TestGuestCannotHijackOrExtendInboundFlows(t *testing.T) {
	h := startPublished(t, []policy.Publish{
		{Protocol: policy.UDP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 6000},
	}, 8, 4)
	// The guest's real service answers from 6000; a second guest socket on
	// 6001 tries to answer the same client through the gateway endpoint.
	service := guestUDPEcho(t, h.guest, 6000, "real:")
	port := h.port(t, 0)
	client, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	_, _ = client.Write([]byte("x"))
	buffer := make([]byte, 64)
	_ = client.SetReadDeadline(time.Now().Add(generous))
	if n, err := client.Read(buffer); err != nil || string(buffer[:n]) != "real:x" {
		t.Fatalf("reply %q err %v", buffer[:n], err)
	}
	gatewayPort := service.lastPeer()
	if gatewayPort == 0 {
		t.Fatal("the guest service saw no peer")
	}
	// Another guest socket sends to the mapping's exact gateway endpoint.
	intruder, err := gonet.DialUDP(h.guest, &tcpip.FullAddress{NIC: 1, Port: 6001}, nil, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer intruder.Close()
	for i := 0; i < 5; i++ {
		_, _ = intruder.WriteTo([]byte("forged"), &net.UDPAddr{IP: net.ParseIP(testGatewayIP), Port: gatewayPort})
	}
	_ = client.SetReadDeadline(time.Now().Add(700 * time.Millisecond))
	if n, err := client.Read(buffer); err == nil {
		t.Fatalf("client received a forged datagram %q", buffer[:n])
	}
	// The real service still answers through the same mapping.
	_, _ = client.Write([]byte("y"))
	_ = client.SetReadDeadline(time.Now().Add(generous))
	if n, err := client.Read(buffer); err != nil || string(buffer[:n]) != "real:y" {
		t.Fatalf("reply %q err %v", buffer[:n], err)
	}
	if opened := len(h.events.kinds("flow-open")); opened != 1 {
		t.Fatalf("the replies came through %d mappings, not one:\n%s", opened, h.events.String())
	}
	// A guest TCP dial to the gateway (a protected address) is denied by
	// egress policy: publication grants nothing outbound.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if conn, err := gonet.DialContextTCP(ctx, h.guest, tcpip.FullAddress{NIC: 1,
		Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), Port: uint16(gatewayPort)}, ipv4.ProtocolNumber); err == nil {
		_ = conn.Close()
		t.Fatal("guest reached the gateway on the published host port")
	}
	// Both the forged datagrams and the TCP dial reached the helper as new
	// guest egress and were refused there.
	var udpDenied, tcpDenied bool
	for _, decision := range h.events.kinds("dial-decision") {
		if decision["finalAddress"] == testGatewayIP && int(decision["port"].(float64)) == gatewayPort &&
			decision["allowed"] == false {
			udpDenied = udpDenied || decision["protocol"] == "udp"
			tcpDenied = tcpDenied || decision["protocol"] == "tcp"
		}
	}
	if !udpDenied || !tcpDenied {
		t.Fatalf("missing denied decisions (udp %v tcp %v):\n%s", udpDenied, tcpDenied, h.events.String())
	}
}

// bindable reports whether another socket can take the address now: a
// TCP server with address reuse (as Go and most servers use), or an
// exclusive UDP socket.
func bindable(t *testing.T, network, address string) bool {
	t.Helper()
	config := net.ListenConfig{Control: reusable}
	if strings.HasPrefix(network, "udp") {
		config.Control = exclusive
		conn, err := config.ListenPacket(context.Background(), network, address)
		if err != nil {
			return false
		}
		_ = conn.Close()
		return true
	}
	listener, err := config.Listen(context.Background(), network, address)
	if err != nil {
		return false
	}
	_ = listener.Close()
	return true
}

func TestBindsAreAllOrNothing(t *testing.T) {
	occupied, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()
	taken := occupied.Addr().(*net.TCPAddr).Port
	free, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	freePort := free.LocalAddr().(*net.UDPAddr).Port
	_ = free.Close()
	entries := []policy.Publish{
		{Protocol: policy.UDP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: uint16(freePort), GuestPort: 1},
		{Protocol: policy.TCP, Scope: "loopback", HostAddress: "::1", HostPort: 0, GuestPort: 2},
		{Protocol: policy.TCP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: uint16(taken), GuestPort: 3},
	}
	compiled, err := policy.Compile(publishPolicy(entries, 8, 4))
	if err != nil {
		t.Fatal(err)
	}
	pair, _ := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	helperConn, _ := net.FileConn(os.NewFile(uintptr(pair[0]), "helper"))
	defer syscall.Close(pair[1])
	events := &eventLog{}
	if _, err := New(compiled, helperConn, events, nil); err == nil ||
		!strings.Contains(err.Error(), "address already in use") {
		t.Fatalf("collision error %v", err)
	}
	if events.String() != "" {
		t.Fatalf("a failed activation emitted events:\n%s", events.String())
	}
	// The two earlier binds were rolled back.
	if !bindable(t, "udp4", fmt.Sprintf("127.0.0.1:%d", freePort)) {
		t.Fatal("the first listener leaked")
	}
}

// On Darwin a socket with address reuse may bind a specific address over
// another socket's wildcard (and the reverse). Publication never does.
func TestPublicationNeverSharesAPortWithAnExistingListener(t *testing.T) {
	for _, holderReuse := range []bool{true, false} {
		config := net.ListenConfig{}
		if !holderReuse {
			config.Control = exclusive
		}
		for _, protocol := range []string{"tcp4", "udp4"} {
			// An existing wildcard holder blocks a concrete publication.
			var port int
			var closer io.Closer
			if protocol == "tcp4" {
				listener, err := config.Listen(context.Background(), protocol, "0.0.0.0:0")
				if err != nil {
					t.Fatal(err)
				}
				port, closer = listener.Addr().(*net.TCPAddr).Port, listener
			} else {
				conn, err := config.ListenPacket(context.Background(), protocol, "0.0.0.0:0")
				if err != nil {
					t.Fatal(err)
				}
				port, closer = conn.LocalAddr().(*net.UDPAddr).Port, conn
			}
			entry := policy.Publish{Protocol: policy.Protocol(protocol[:3]), Scope: "loopback",
				HostAddress: "127.0.0.1", HostPort: uint16(port), GuestPort: 1}
			if bound, err := bindPublished([]policy.Publish{entry}); err == nil {
				bound[0].Close()
				t.Fatalf("%s reuse=%v: a concrete bind shadowed a wildcard holder", protocol, holderReuse)
			}
			_ = closer.Close()
		}
		// An existing specific holder blocks a wildcard publication.
		listener, err := config.Listen(context.Background(), "tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		port := listener.Addr().(*net.TCPAddr).Port
		entry := policy.Publish{Protocol: policy.TCP, Scope: "lan", HostAddress: "0.0.0.0",
			HostPort: uint16(port), GuestPort: 1}
		if bound, err := bindPublished([]policy.Publish{entry}); err == nil {
			bound[0].Close()
			t.Fatalf("reuse=%v: a wildcard bind overlapped a specific holder", holderReuse)
		}
		_ = listener.Close()
	}
	// With the holders gone, both forms bind and later release.
	free, _ := net.Listen("tcp4", "127.0.0.1:0")
	port := free.Addr().(*net.TCPAddr).Port
	_ = free.Close()
	bound, err := bindPublished([]policy.Publish{{Protocol: policy.TCP, Scope: "lan", HostAddress: "0.0.0.0",
		HostPort: uint16(port), GuestPort: 1}})
	if err != nil {
		t.Fatal(err)
	}
	bound[0].Close()
}

func TestIPv6LoopbackStaysIPv6LoopbackOnly(t *testing.T) {
	h := startPublished(t, []policy.Publish{
		{Protocol: policy.TCP, Scope: "loopback", HostAddress: "::1", HostPort: 0, GuestPort: 8080},
	}, 8, 4)
	guestTCPEcho(t, h.guest, 8080, "v6:")
	port := h.port(t, 0)
	listener := h.session.published[0].tcp.Addr().(*net.TCPAddr)
	if !listener.IP.Equal(net.IPv6loopback) {
		t.Fatalf("bound %v", listener)
	}
	client, err := net.Dial("tcp6", fmt.Sprintf("[::1]:%d", port))
	if err != nil {
		t.Fatal(err)
	}
	_ = client.(*net.TCPConn).CloseWrite()
	_ = client.SetReadDeadline(time.Now().Add(generous))
	if reply, err := io.ReadAll(client); err != nil || string(reply) != "v6:" {
		t.Fatalf("reply %q err %v", reply, err)
	}
	_ = client.Close()
	// IPv4 and IPv6 ports are separate, so another process (a parallel test
	// package) may hold this port number on 127.0.0.1 (S01E). What must not
	// happen is this session serving it: no new flow, no reply from the guest.
	opened := len(h.events.kinds("flow-open"))
	if conn, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", port), time.Second); err == nil {
		_ = conn.(*net.TCPConn).CloseWrite()
		_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		reply, _ := io.ReadAll(conn)
		_ = conn.Close()
		if strings.HasPrefix(string(reply), "v6:") || len(h.events.kinds("flow-open")) != opened {
			t.Fatal("an IPv6 loopback publication accepted IPv4")
		}
	}
}

func TestSessionCloseReleasesEveryListener(t *testing.T) {
	// Worker loss reaches the helper as lifecycle (control) EOF; a datagram
	// packet socket reports no EOF. Helper death is the process test.
	for _, closer := range []string{"control"} {
		t.Run(closer, func(t *testing.T) {
			h := startPublished(t, []policy.Publish{
				{Protocol: policy.TCP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 80},
				{Protocol: policy.UDP, Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 53},
			}, 8, 4)
			guestTCPEcho(t, h.guest, 80, "")
			tcpPort, udpPort := h.port(t, 0), h.port(t, 1)
			client, err := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", tcpPort))
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			h.events.waitFor(t, "flow-open", 1)
			_ = h.control.Close()
			closed := h.events.waitFor(t, "closed", 1)[0]
			if closed["flowsClosed"].(float64) != 1 {
				t.Fatalf("closed %v", closed)
			}
			for _, check := range []struct{ network, address string }{
				{"tcp4", fmt.Sprintf("127.0.0.1:%d", tcpPort)},
				{"udp4", fmt.Sprintf("127.0.0.1:%d", udpPort)},
			} {
				if !bindable(t, check.network, check.address) {
					t.Fatalf("%s %s still bound after close", check.network, check.address)
				}
			}
			_ = client.SetReadDeadline(time.Now().Add(3 * time.Second))
			if _, err := client.Read(make([]byte, 1)); err == nil {
				t.Fatal("the active inbound flow survived session close")
			}
		})
	}
}

type flakyListener struct {
	net.Listener
	mu     sync.Mutex
	errors []error
}

func (l *flakyListener) Accept() (net.Conn, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.errors) == 0 {
		return nil, net.ErrClosed
	}
	err := l.errors[0]
	l.errors = l.errors[1:]
	return nil, err
}

// A transient accept error (EMFILE) must not silently stop a listener
// that stays bound; only closing ends the loop.
func TestTransientListenerErrorsDoNotStopServing(t *testing.T) {
	events := &eventLog{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &Session{events: &eventSink{w: events}, ctx: ctx}
	listener := &published{entry: policy.Publish{Protocol: policy.TCP, GuestPort: 80},
		tcp: &flakyListener{errors: []error{syscall.EMFILE, syscall.ENFILE}}}
	done := make(chan struct{})
	go func() { s.serveTCP(listener); close(done) }()
	select {
	case <-done:
	case <-time.After(generous):
		t.Fatal("serveTCP did not end after the listener closed")
	}
	if got := strings.Count(events.String(), `"reason":"listener-error"`); got != 2 {
		t.Fatalf("listener-error events %d:\n%s", got, events.String())
	}
}
