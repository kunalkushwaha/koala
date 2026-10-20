package session

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/faults"
	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

// S01B1: published ports. Every listener is bound before the session exists;
// traffic reaches only the fixed guest address and the declared guest port
// through the private stack, under the session's flow quotas.

const defaultUDPIdle = 60 * time.Second

type published struct {
	entry policy.Publish // as requested
	port  uint16         // actually bound
	tcp   net.Listener
	udp   net.PacketConn
}

func (p *published) Close() error {
	if p.tcp != nil {
		return p.tcp.Close()
	}
	return p.udp.Close()
}

func (p *published) report() map[string]any {
	return map[string]any{"protocol": string(p.entry.Protocol), "scope": p.entry.Scope,
		"hostAddress": p.entry.HostAddress, "hostPort": p.port, "guestPort": p.entry.GuestPort}
}

func socketOptions(reuseAddress int) func(string, string, syscall.RawConn) error {
	return func(_, _ string, raw syscall.RawConn) error {
		var failure error
		if err := raw.Control(func(fd uintptr) {
			if failure = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, reuseAddress); failure != nil {
				return
			}
			failure = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, soReusePort, 0)
		}); err != nil {
			return err
		}
		return failure
	}
}

// exclusive clears address and port reuse: any socket on the port, exact,
// wildcard or specific, makes the bind fail.
var exclusive = socketOptions(0)

// reusable allows rebinding a TCP port whose earlier connections sit in
// TIME_WAIT. On Darwin it also lets a specific bind and a wildcard bind
// coexist, so bindTCP holds probes on the other form while it binds.
var reusable = socketOptions(1)

// localAddresses lists the host's current addresses of one family.
var localAddresses = func(v6 bool) ([]netip.Addr, error) {
	interfaces, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	var result []netip.Addr
	for _, value := range interfaces {
		prefix, err := netip.ParsePrefix(value.String())
		if err != nil || prefix.Addr().Is6() != v6 || prefix.Addr().Zone() != "" {
			continue
		}
		result = append(result, prefix.Addr())
	}
	return result, nil
}

// bindTCP binds with address reuse but refuses to share the port with an
// existing listener. Where the host allows the two forms to coexist
// (shadowProbes), a specific address holds a wildcard probe while it binds, so
// an existing wildcard listener is detected rather than shadowed, and a
// wildcard holds probes on every local address, so an existing specific
// listener is detected rather than left shadowing part of the publication.
// Linux refuses such overlaps itself.
func bindTCP(network string, address netip.Addr, port uint16) (net.Listener, error) {
	config := net.ListenConfig{Control: reusable}
	listen := func(target netip.Addr, port uint16) (net.Listener, error) {
		return config.Listen(context.Background(), network,
			net.JoinHostPort(target.String(), strconv.Itoa(int(port))))
	}
	if port == 0 {
		// The kernel picks a port no socket holds in any form.
		probe, err := (&net.ListenConfig{Control: exclusive}).Listen(context.Background(), network,
			net.JoinHostPort(address.String(), "0"))
		if err != nil {
			return nil, err
		}
		if err := afterExclusiveBind(probe); err != nil {
			_ = probe.Close()
			return nil, err
		}
		return probe, nil
	}
	if !shadowProbes {
		return listen(address, port)
	}
	var probes []net.Listener
	defer func() {
		for _, probe := range probes {
			_ = probe.Close()
		}
	}()
	var others []netip.Addr
	if address.IsUnspecified() {
		local, err := localAddresses(address.Is6())
		if err != nil {
			return nil, err
		}
		others = local
	} else if address.Is4() {
		others = []netip.Addr{netip.IPv4Unspecified()}
	} else {
		others = []netip.Addr{netip.IPv6Unspecified()}
	}
	for _, other := range others {
		probe, err := listen(other, port)
		if err != nil {
			return nil, fmt.Errorf("port %d is held on %s: %w", port, other, err)
		}
		probes = append(probes, probe)
	}
	return listen(address, port)
}

// bindPublished binds every entry or none: a failure closes what was bound.
func bindPublished(entries []policy.Publish) ([]*published, error) {
	config := net.ListenConfig{Control: exclusive}
	bound := make([]*published, 0, len(entries))
	fail := func(err error) ([]*published, error) {
		for _, listener := range bound {
			_ = listener.Close()
		}
		return nil, err
	}
	for _, entry := range entries {
		address, err := policy.BindAddress(entry.Scope, entry.HostAddress)
		if err != nil {
			return fail(err)
		}
		family := "4"
		if address.Is6() {
			family = "6"
		}
		endpoint := net.JoinHostPort(address.String(), strconv.Itoa(int(entry.HostPort)))
		listener := &published{entry: entry}
		switch entry.Protocol {
		case policy.TCP:
			listener.tcp, err = bindTCP("tcp"+family, address, entry.HostPort)
			if err == nil {
				listener.port = uint16(listener.tcp.Addr().(*net.TCPAddr).Port)
			}
		case policy.UDP:
			listener.udp, err = config.ListenPacket(context.Background(), "udp"+family, endpoint)
			if err == nil {
				listener.port = uint16(listener.udp.LocalAddr().(*net.UDPAddr).Port)
			}
		default:
			err = fmt.Errorf("unsupported protocol %q", entry.Protocol)
		}
		if err != nil {
			return fail(fmt.Errorf("publish %s %s: %w", entry.Protocol, endpoint, err))
		}
		bound = append(bound, listener)
	}
	return bound, nil
}

func (s *Session) guestEndpoint(port uint16) tcpip.FullAddress {
	return tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(s.policy.GuestIP().As4()), Port: port}
}

func (s *Session) servePublished() {
	for _, listener := range s.published {
		s.wg.Add(1)
		if listener.tcp != nil {
			go func() { defer s.wg.Done(); s.serveTCP(listener) }()
		} else {
			go func() { defer s.wg.Done(); s.serveUDP(listener) }()
		}
	}
}

func (s *Session) inboundEvent(listener *published, extra map[string]any) map[string]any {
	event := map[string]any{"protocol": string(listener.entry.Protocol), "direction": "inbound",
		"hostPort": listener.port, "guestPort": listener.entry.GuestPort}
	for key, value := range extra {
		event[key] = value
	}
	return event
}

// retry reports whether a listener error is transient (for example
// EMFILE): the listener stays bound, so it keeps serving after a pause.
func (s *Session) retry(listener *published, err error) bool {
	if errors.Is(err, net.ErrClosed) || s.ctx.Err() != nil {
		return false
	}
	s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "listener-error",
		"error": err.Error()}))
	select {
	case <-s.ctx.Done():
		return false
	case <-time.After(100 * time.Millisecond):
		return true
	}
}

func (s *Session) serveTCP(listener *published) {
	for {
		client, err := listener.tcp.Accept()
		if err != nil {
			if s.retry(listener, err) {
				continue
			}
			return
		}
		faults.Hit("net.published-accepted")
		if !s.beginDial() {
			_ = client.Close()
			s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "pending-dial-limit"}))
			continue
		}
		go s.inboundTCP(listener, client)
	}
}

func (s *Session) inboundTCP(listener *published, client net.Conn) {
	ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
	guest, err := gonet.DialContextTCP(ctx, s.stack, s.guestEndpoint(listener.entry.GuestPort), ipv4.ProtocolNumber)
	cancel()
	s.endDial()
	if err != nil {
		_ = client.Close()
		s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "guest-unreachable"}))
		return
	}
	flowID, err := s.flows.add(multiCloser{guest, client})
	if err != nil {
		_ = guest.Close()
		_ = client.Close()
		s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "active-flow-limit"}))
		return
	}
	defer s.flows.remove(flowID)
	s.events.emit("flow-open", s.inboundEvent(listener, map[string]any{"id": flowID}))
	proxyStream(client, guest)
	s.events.emit("flow-close", map[string]any{"id": flowID})
}

// udpMapping is one host client of a UDP listener: a stack endpoint
// connected to guest:port, which accepts replies only from that tuple.
type udpMapping struct {
	guest *gonet.UDPConn
	last  atomic.Int64
}

func (s *Session) serveUDP(listener *published) {
	var mu sync.Mutex
	mappings := map[netip.AddrPort]*udpMapping{}
	buffer := make([]byte, 65535)
	for {
		n, from, err := listener.udp.ReadFrom(buffer)
		if err != nil {
			if s.retry(listener, err) {
				continue
			}
			return
		}
		client := from.(*net.UDPAddr).AddrPort()
		mu.Lock()
		mapping := mappings[client]
		mu.Unlock()
		if mapping == nil {
			guestAddress := s.guestEndpoint(listener.entry.GuestPort)
			conn, err := gonet.DialUDP(s.stack, nil, &guestAddress, ipv4.ProtocolNumber)
			if err != nil {
				s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "guest-unreachable"}))
				continue
			}
			flowID, err := s.flows.add(conn)
			if err != nil {
				_ = conn.Close()
				s.events.emit("flow-denied", s.inboundEvent(listener, map[string]any{"reason": "active-flow-limit"}))
				continue
			}
			mapping = &udpMapping{guest: conn}
			mapping.last.Store(time.Now().UnixNano())
			mu.Lock()
			mappings[client] = mapping
			mu.Unlock()
			s.events.emit("flow-open", s.inboundEvent(listener, map[string]any{"id": flowID}))
			go func() {
				s.relayReplies(listener, mapping, from)
				mu.Lock()
				delete(mappings, client)
				mu.Unlock()
				_ = conn.Close()
				s.flows.remove(flowID)
				s.events.emit("flow-close", map[string]any{"id": flowID})
			}()
		}
		mapping.last.Store(time.Now().UnixNano())
		if _, err := mapping.guest.Write(buffer[:n]); err != nil {
			_ = mapping.guest.Close()
		}
	}
}

// relayReplies returns guest datagrams to the one client until the mapping
// has been idle in both directions for the idle period, or is closed.
func (s *Session) relayReplies(listener *published, mapping *udpMapping, client net.Addr) {
	idle := s.udpIdle
	if idle <= 0 {
		idle = defaultUDPIdle
	}
	buffer := make([]byte, 65535)
	for {
		deadline := time.Unix(0, mapping.last.Load()).Add(idle)
		_ = mapping.guest.SetReadDeadline(deadline)
		n, err := mapping.guest.Read(buffer)
		if err != nil {
			var timeout net.Error
			if errors.As(err, &timeout) && timeout.Timeout() &&
				time.Since(time.Unix(0, mapping.last.Load())) < idle {
				continue
			}
			return
		}
		mapping.last.Store(time.Now().UnixNano())
		if _, err := listener.udp.WriteTo(buffer[:n], client); err != nil {
			return
		}
	}
}
