package session

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"github.com/koala-vm/koala/networkhelper/internal/faults"
	"github.com/koala-vm/koala/networkhelper/internal/policy"
	mdns "github.com/miekg/dns"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

type Dialer interface {
	DialContext(context.Context, string, string) (net.Conn, error)
}

type Session struct {
	policy     *policy.Compiled
	packet     net.Conn
	guard      *frameGuard
	events     *eventSink
	dialer     Dialer
	stack      *stack.Stack
	switcher   *tap.Switch
	flows      *flowSet
	pending    chan struct{}
	ctx        context.Context
	cancel     context.CancelFunc
	closeOnce  sync.Once
	wg         sync.WaitGroup
	dnsClosers []io.Closer
	// resolver is the host resolver for internet DNS (nil: the system's);
	// dnsSlots bounds concurrent host lookups.
	resolver Resolver
	dnsSlots chan struct{}
	// published listeners are bound before New returns (S01B1).
	published []*published
	udpIdle   time.Duration
	// broker is the koala-broker channel (B01A2); nil without broker grants.
	broker *brokerChannel
	// udpTuples are the UDP flows being set up or live (S01D): one setup
	// per 4-tuple.
	udpMu     sync.Mutex
	udpTuples map[stack.TransportEndpointID]struct{}
	// dialWait bounds how long a TCP connect beyond the pending-dial limit
	// waits for a slot (S01G); zero means defaultDialWait. dialWaiters counts
	// the connects waiting now.
	dialWait    time.Duration
	dialWaiters atomic.Int32
	// countersEvery is how often changed NIC counters are reported (W17C);
	// zero means defaultCountersEvery.
	countersEvery time.Duration
	countersMu    sync.Mutex
	lastCounters  nicCounters
	// readySent is set once ready is emitted: a session that never got
	// there closes with closed alone, as the event contract has it.
	readySent atomic.Bool
	// domainHolds are the addresses granted names resolved to (W19A).
	domainHolds domainHolds
}

const defaultCountersEvery = 5 * time.Second

// nicCounters are the guest NIC's totals, from the guest's side: the stack
// receives what the guest sends (W17C).
type nicCounters struct {
	sentBytes, receivedBytes, sentPackets, receivedPackets uint64
}

func (s *Session) nicCounters() nicCounters {
	info, ok := s.stack.NICInfo()[1]
	if !ok {
		return nicCounters{}
	}
	return nicCounters{
		sentBytes: info.Stats.Rx.Bytes.Value(), receivedBytes: info.Stats.Tx.Bytes.Value(),
		sentPackets: info.Stats.Rx.Packets.Value(), receivedPackets: info.Stats.Tx.Packets.Value(),
	}
}

// reportCounters emits a counters event when the totals changed since the
// last one, or always when final (just before closed). After the session is
// cancelled only the final report is made, so none follows closed; and none
// at all before ready, so a session that fails to start sends closed alone.
func (s *Session) reportCounters(final bool) {
	s.countersMu.Lock()
	defer s.countersMu.Unlock()
	if !s.readySent.Load() || (!final && s.ctx.Err() != nil) {
		return
	}
	now := s.nicCounters()
	if !final && now == s.lastCounters {
		return
	}
	s.lastCounters = now
	s.events.emit("counters", map[string]any{
		"guestSentBytes": now.sentBytes, "guestReceivedBytes": now.receivedBytes,
		"guestSentPackets": now.sentPackets, "guestReceivedPackets": now.receivedPackets,
	})
}

func (s *Session) reportCountersPeriodically() {
	every := s.countersEvery
	if every <= 0 {
		every = defaultCountersEvery
	}
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
			s.reportCounters(false)
		}
	}
}

type controlMessage struct {
	Type               string   `json:"type,omitempty"`
	Command            string   `json:"command"`
	RouteRevision      uint64   `json:"routeRevision"`
	PolicyDigest       string   `json:"policyDigest"`
	ProhibitedPrefixes []string `json:"prohibitedPrefixes"`
	ProtectedPrefixes  []string `json:"protectedPrefixes"`
	HostPrefixes       []string `json:"hostPrefixes"`
}

func New(compiled *policy.Compiled, packet net.Conn, events io.Writer, dialer Dialer) (*Session, error) {
	if dialer == nil {
		dialer = &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}
	}
	guestMAC, err := net.ParseMAC(compiled.GuestMAC)
	if err != nil {
		return nil, fmt.Errorf("guest MAC: %w", err)
	}
	gatewayMAC, err := net.ParseMAC(compiled.GatewayMAC)
	if err != nil {
		return nil, fmt.Errorf("gateway MAC: %w", err)
	}
	_ = gatewayMAC
	sink := &eventSink{w: events}
	guard := newFrameGuard(packet, guestMAC, net.ParseIP(compiled.GuestAddress), sink)
	endpoint, err := tap.NewLinkEndpoint(false, 1500, compiled.GatewayMAC, compiled.GatewayAddress, aliasStrings(compiled))
	if err != nil {
		return nil, err
	}
	switcher := tap.NewSwitch(false)
	endpoint.Connect(switcher)
	switcher.Connect(endpoint)
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
	})
	if terr := s.CreateNIC(1, endpoint); terr != nil {
		return nil, errors.New(terr.String())
	}
	gateway := net.ParseIP(compiled.GatewayAddress).To4()
	if terr := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFrom4Slice(gateway).WithPrefix(),
	}, stack.AddressProperties{}); terr != nil {
		return nil, errors.New(terr.String())
	}
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)
	_, cidr, _ := net.ParseCIDR("192.168.127.0/24")
	subnet, terr := tcpip.NewSubnet(tcpip.AddrFrom4Slice(cidr.IP.To4()), tcpip.MaskFromBytes(cidr.Mask))
	if terr != nil {
		return nil, terr
	}
	s.SetRouteTable([]tcpip.Route{{Destination: subnet, NIC: 1}})
	ctx, cancel := context.WithCancel(context.Background())
	session := &Session{policy: compiled, packet: packet, guard: guard, events: sink, dialer: dialer,
		stack: s, switcher: switcher, flows: newFlowSet(compiled.MaxActiveFlows),
		pending: make(chan struct{}, compiled.MaxPendingDials), ctx: ctx, cancel: cancel,
		udpTuples: make(map[stack.TransportEndpointID]struct{}),
		dnsSlots:  make(chan struct{}, max(1, compiled.MaxDNSLookups))}
	if err := session.installDNS(); err != nil {
		cancel()
		return nil, err
	}
	tcpForwarder := tcp.NewForwarder(s, 0, compiled.MaxActiveFlows, session.forwardTCP)
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcpForwarder.HandlePacket)
	udpForwarder := udp.NewForwarder(s, session.forwardUDP)
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udpForwarder.HandlePacket)
	if session.published, err = bindPublished(compiled.Publish); err != nil {
		cancel()
		for _, closer := range session.dnsClosers {
			_ = closer.Close()
		}
		s.Close()
		return nil, err
	}
	return session, nil
}

func aliasStrings(compiled *policy.Compiled) []string {
	result := make([]string, 0, len(compiled.Aliases)+len(compiled.Brokers))
	for _, alias := range compiled.Aliases {
		result = append(result, alias.GuestAddress)
	}
	for _, broker := range compiled.Brokers {
		result = append(result, broker.GuestAddress)
	}
	return result
}

// AttachBroker gives the session its koala-broker channel (B01A2). Without
// one, broker aliases resolve but their connections are refused.
func (s *Session) AttachBroker(conn *net.UnixConn) {
	s.broker = newBrokerChannel(conn)
}

func (s *Session) Run(control io.Reader) error {
	s.servePublished()
	reports := make([]map[string]any, 0, len(s.published))
	for _, listener := range s.published {
		reports = append(reports, listener.report())
	}
	s.events.emit("ready", map[string]any{"vmID": s.policy.VMID, "runID": s.policy.RunID,
		"policyDigest": s.policy.Digest(), "routeRevision": s.policy.RouteRevision, "published": reports})
	s.readySent.Store(true)
	faults.Hit("net.ready")
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		s.reportCountersPeriodically()
	}()
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		if err := s.controlLoop(control); err != nil && !errors.Is(err, io.EOF) {
			s.events.emit("control-failure", map[string]any{"error": err.Error()})
		}
		s.Close("control-closed")
	}()
	err := s.switcher.Accept(s.ctx, s.guard, types.VfkitProtocol)
	if err != nil && s.ctx.Err() == nil {
		s.events.emit("packet-failure", map[string]any{"error": err.Error()})
	}
	s.Close("packet-closed")
	s.wg.Wait()
	return nil
}

func (s *Session) Close(reason string) {
	s.closeOnce.Do(func() {
		// Listeners close first: no new inbound connection after this.
		for _, listener := range s.published {
			_ = listener.Close()
		}
		s.cancel()
		closed := s.flows.closeAll()
		if s.broker != nil {
			_ = s.broker.Close()
		}
		for _, closer := range s.dnsClosers {
			_ = closer.Close()
		}
		_ = s.packet.Close()
		s.reportCounters(true)
		s.events.emit("closed", map[string]any{"reason": reason, "flowsClosed": closed,
			"framesDenied": s.guard.dropped.Load()})
	})
}

func (s *Session) controlLoop(reader io.Reader) error {
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 4096), 1<<20)
	for scanner.Scan() {
		var message controlMessage
		decoder := json.NewDecoder(bytes.NewReader(scanner.Bytes()))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&message); err != nil {
			return err
		}
		var trailing any
		if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
			if err == nil {
				return errors.New("control contains trailing value")
			}
			return err
		}
		command := message.Command
		if message.Type != "" {
			if command != "" {
				return errors.New("control contains both type and command")
			}
			command = message.Type
		}
		switch command {
		case "suspend":
			s.policy.Suspend()
			closed := s.flows.closeAll()
			s.events.emit("suspended", map[string]any{"requestedRevision": message.RouteRevision, "flowsClosed": closed})
		case "resume":
			if message.PolicyDigest != s.policy.Digest() {
				return errors.New("resume policy digest mismatch")
			}
			if err := s.policy.Resume(message.RouteRevision, message.ProhibitedPrefixes,
				message.ProtectedPrefixes, message.HostPrefixes); err != nil {
				return err
			}
			s.events.emit("resumed", map[string]any{"routeRevision": message.RouteRevision})
		case "close":
			return io.EOF
		default:
			return fmt.Errorf("unsupported control command %q", command)
		}
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	return io.EOF
}

func (s *Session) authorize(protocolValue policy.Protocol, guest tcpip.Address, port uint16) (policy.Decision, netip.Addr) {
	guestAddress, ok := netip.AddrFromSlice(guest.AsSlice())
	if !ok {
		decision := policy.Decision{Reason: "malformed-address", Protocol: string(protocolValue), Port: port,
			RouteRevision: s.policy.RouteRevision}
		s.events.emit("dial-decision", decisionMap(decision))
		return decision, netip.Addr{}
	}
	final := s.policy.Translate(guestAddress)
	revision := s.policy.CurrentRouteRevision()
	decision := s.policy.Authorize(protocolValue, guestAddress, port, revision)
	s.events.emit("dial-decision", decisionMap(decision))
	return decision, final
}

func decisionMap(decision policy.Decision) map[string]any {
	return map[string]any{"allowed": decision.Allowed, "reason": decision.Reason, "protocol": decision.Protocol,
		"guestAddress": decision.GuestAddress, "finalAddress": decision.FinalAddress, "port": decision.Port,
		"routeRevision": decision.RouteRevision}
}

// forwardTCP sets up one TCP flow. gVisor runs each request on its own
// goroutine and holds at most the active-flow limit of them, so a connect
// beyond the pending-dial limit can wait here for a slot at no extra cost
// (S01G). While it waits, the forwarder ignores the guest's retransmitted
// SYNs; past the wait the SYN is dropped, not refused, and the guest's next
// retransmission tries again, as with a busy server.
func (s *Session) forwardTCP(request *tcp.ForwarderRequest) {
	if !s.awaitDial() {
		request.Complete(false)
		s.events.emit("flow-denied", map[string]any{"protocol": "tcp", "reason": "pending-dial-limit"})
		return
	}
	go func() {
		pending := true
		defer func() {
			if pending {
				s.endDial()
			}
		}()
		id := request.ID()
		decision, final := s.authorize(policy.TCP, id.LocalAddress, id.LocalPort)
		if !decision.Allowed {
			request.Complete(true)
			return
		}
		if decision.Reason == "broker" {
			// No dial: the connection goes to koala-broker over its channel.
			pending = false
			s.relayBroker(request, final, id.LocalPort)
			return
		}
		if decision.Reason == policy.DomainCandidate {
			// W19A: allowed only for a held address and a granted name.
			pending = false
			s.forwardDomain(request, final, id.LocalPort)
			return
		}
		outbound, err := s.dialer.DialContext(s.ctx, "tcp4", net.JoinHostPort(final.String(), fmt.Sprint(id.LocalPort)))
		s.endDial()
		pending = false
		if err != nil {
			s.events.emit("dial-failure", map[string]any{"protocol": "tcp", "address": final.String(), "port": id.LocalPort, "error": err.Error()})
			request.Complete(true)
			return
		}
		var wq waiter.Queue
		endpoint, terr := request.CreateEndpoint(&wq)
		request.Complete(terr != nil)
		if terr != nil {
			_ = outbound.Close()
			return
		}
		guest := gonet.NewTCPConn(&wq, endpoint)
		flowID, err := s.flows.add(multiCloser{guest, outbound})
		if err != nil {
			s.events.emit("flow-denied", map[string]any{"protocol": "tcp", "reason": "active-flow-limit"})
			_ = guest.Close()
			_ = outbound.Close()
			return
		}
		defer s.flows.remove(flowID)
		s.events.emit("flow-open", map[string]any{"id": flowID, "protocol": "tcp", "address": final.String(), "port": id.LocalPort})
		proxyStream(guest, outbound)
		s.events.emit("flow-close", map[string]any{"id": flowID})
	}()
}

// relayBroker passes one guest connection to koala-broker. The caller has
// already authorized it; this releases the pending-dial slot it holds. A
// missing or unresponsive broker refuses the connection (RST), as a failed
// host-service dial does.
func (s *Session) relayBroker(request *tcp.ForwarderRequest, alias netip.Addr, port uint16) {
	grant, ok := s.policy.BrokerAt(alias)
	var local net.Conn
	var err error = errBrokerUnavailable
	if ok && s.broker != nil {
		local, err = s.broker.Connect(grant)
	}
	s.endDial()
	if err != nil {
		s.events.emit("flow-denied", map[string]any{"protocol": "tcp", "reason": "broker-unavailable",
			"address": alias.String(), "port": port})
		request.Complete(true)
		return
	}
	var wq waiter.Queue
	endpoint, terr := request.CreateEndpoint(&wq)
	request.Complete(terr != nil)
	if terr != nil {
		_ = local.Close()
		return
	}
	guest := gonet.NewTCPConn(&wq, endpoint)
	flowID, err := s.flows.add(multiCloser{guest, local})
	if err != nil {
		s.events.emit("flow-denied", map[string]any{"protocol": "tcp", "reason": "active-flow-limit"})
		_ = guest.Close()
		_ = local.Close()
		return
	}
	defer s.flows.remove(flowID)
	s.events.emit("flow-open", map[string]any{"id": flowID, "protocol": "tcp",
		"address": grant + ".broker.koala.internal", "port": port})
	proxyStream(guest, local)
	s.events.emit("flow-close", map[string]any{"id": flowID})
}

// forwardUDP sets up one UDP flow. gVisor's forwarder offers every datagram
// that matches no endpoint, so the first datagrams of a flow, sent together
// (QUIC sends several), can each arrive before its endpoint exists. Only the
// first sets the flow up; the others are dropped, as datagrams may be, and
// the sender retransmits (S01D). A second setup for the tuple would take a
// pending-dial slot only to fail to register its endpoint; before S01F's
// gVisor, that failure also deadlocked and kept the slot forever.
//
// It always reports the datagram handled: the guest gets no ICMP answer for
// a datagram that is denied or dropped (S01F).
func (s *Session) forwardUDP(request *udp.ForwarderRequest) bool {
	tuple := request.ID()
	if !s.claimUDP(tuple) {
		return true
	}
	if !s.beginDial() {
		s.releaseUDP(tuple)
		s.events.emit("flow-denied", map[string]any{"protocol": "udp", "reason": "pending-dial-limit"})
		return true
	}
	go func() {
		defer s.releaseUDP(tuple) // last: after the flow's endpoint is closed
		pending := true
		defer func() {
			if pending {
				s.endDial()
			}
		}()
		id := request.ID()
		decision, final := s.authorize(policy.UDP, id.LocalAddress, id.LocalPort)
		if !decision.Allowed {
			return
		}
		var wq waiter.Queue
		endpoint, terr := request.CreateEndpoint(&wq)
		if terr != nil {
			return
		}
		guest := gonet.NewUDPConn(&wq, endpoint)
		outbound, err := s.dialer.DialContext(s.ctx, "udp4", net.JoinHostPort(final.String(), fmt.Sprint(id.LocalPort)))
		s.endDial()
		pending = false
		if err != nil {
			_ = guest.Close()
			return
		}
		flowID, err := s.flows.add(multiCloser{guest, outbound})
		if err != nil {
			s.events.emit("flow-denied", map[string]any{"protocol": "udp", "reason": "active-flow-limit"})
			_ = guest.Close()
			_ = outbound.Close()
			return
		}
		defer s.flows.remove(flowID)
		s.events.emit("flow-open", map[string]any{"id": flowID, "protocol": "udp", "address": final.String(), "port": id.LocalPort})
		proxyDatagrams(guest, outbound)
		s.events.emit("flow-close", map[string]any{"id": flowID})
	}()
	return true
}

func (s *Session) beginDial() bool {
	select {
	case s.pending <- struct{}{}:
		return true
	default:
		return false
	}
}

func (s *Session) endDial() { <-s.pending }

// defaultDialWait is twice the dialer's timeout: a slot frees within it
// unless the VM keeps every slot busy with slow dials.
const defaultDialWait = 10 * time.Second

// awaitDial takes a pending-dial slot, waiting up to the dial wait for one
// (S01G). Waiters are served in arrival order: Go queues blocked senders.
func (s *Session) awaitDial() bool {
	if s.beginDial() {
		return true
	}
	wait := s.dialWait
	if wait <= 0 {
		wait = defaultDialWait
	}
	s.dialWaiters.Add(1)
	defer s.dialWaiters.Add(-1)
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case s.pending <- struct{}{}:
		return true
	case <-timer.C:
	case <-s.ctx.Done():
	}
	return false
}

// claimUDP reports whether this request may set up the flow for tuple: true
// once, until releaseUDP.
func (s *Session) claimUDP(tuple stack.TransportEndpointID) bool {
	s.udpMu.Lock()
	defer s.udpMu.Unlock()
	if _, taken := s.udpTuples[tuple]; taken {
		return false
	}
	s.udpTuples[tuple] = struct{}{}
	return true
}

func (s *Session) releaseUDP(tuple stack.TransportEndpointID) {
	s.udpMu.Lock()
	delete(s.udpTuples, tuple)
	s.udpMu.Unlock()
}

type multiCloser []io.Closer

func (m multiCloser) Close() error {
	for _, closer := range m {
		_ = closer.Close()
	}
	return nil
}

func proxyStream(a, b net.Conn) {
	done := make(chan struct{}, 2)
	copyOne := func(destination, source net.Conn) {
		_, _ = io.Copy(destination, source)
		if half, ok := destination.(interface{ CloseWrite() error }); ok {
			_ = half.CloseWrite()
		}
		done <- struct{}{}
	}
	go copyOne(a, b)
	go copyOne(b, a)
	<-done
	<-done
	_ = a.Close()
	_ = b.Close()
}

func proxyDatagrams(a, b net.Conn) {
	done := make(chan struct{}, 2)
	copyOne := func(destination, source net.Conn) {
		buffer := make([]byte, 65507)
		for {
			_ = source.SetReadDeadline(time.Now().Add(10 * time.Second))
			n, err := source.Read(buffer)
			if err != nil {
				break
			}
			if _, err = destination.Write(buffer[:n]); err != nil {
				break
			}
		}
		done <- struct{}{}
	}
	go copyOne(a, b)
	go copyOne(b, a)
	<-done
	_ = a.Close()
	_ = b.Close()
	<-done
}

func (s *Session) installDNS() error {
	address := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4Slice(net.ParseIP(s.policy.GatewayAddress).To4()), Port: 53}
	udpConn, err := gonet.DialUDP(s.stack, &address, nil, ipv4.ProtocolNumber)
	if err != nil {
		return err
	}
	tcpListener, err := gonet.ListenTCP(s.stack, address, ipv4.ProtocolNumber)
	if err != nil {
		_ = udpConn.Close()
		return err
	}
	handler := mdns.HandlerFunc(s.handleDNS)
	udpServer := &mdns.Server{PacketConn: udpConn, Handler: handler, UDPSize: 1232}
	// L10G: DNS over TCP from the guest is bounded: a few connections at a
	// time (further ones wait in the stack's backlog), a short read timeout
	// and idle time, and a few queries per connection.
	tcpServer := &mdns.Server{
		Listener: newLimitListener(tcpListener, dnsTCPConnections), Handler: handler,
		ReadTimeout: 2 * time.Second, MaxTCPQueries: 16,
		IdleTimeout: func() time.Duration { return 4 * time.Second },
	}
	s.dnsClosers = append(s.dnsClosers, udpConn, tcpListener)
	s.wg.Add(2)
	go func() { defer s.wg.Done(); _ = udpServer.ActivateAndServe() }()
	go func() { defer s.wg.Done(); _ = tcpServer.ActivateAndServe() }()
	return nil
}

// Resolver is the host resolver the helper may use for internet DNS.
type Resolver interface {
	LookupNetIP(ctx context.Context, network, host string) ([]netip.Addr, error)
}

// handleDNS answers controlled aliases locally and, only with internet on,
// forwards one bounded IN/A question to the host resolver. DNS is discovery
// only: every later dial is classified again by policy.Authorize.
func (s *Session) handleDNS(writer mdns.ResponseWriter, request *mdns.Msg) {
	response := new(mdns.Msg)
	response.SetReply(request)
	response.RecursionAvailable = s.policy.Internet
	reply := func(rcode int, reason string, extra map[string]any) {
		response.Rcode = rcode
		event := map[string]any{"allowed": rcode == mdns.RcodeSuccess, "reason": reason}
		for key, value := range extra {
			event[key] = value
		}
		s.events.emit("dns-decision", event)
		response.Truncate(1232)
		_ = writer.WriteMsg(response)
	}
	if request.Opcode != mdns.OpcodeQuery || len(request.Question) != 1 {
		reply(mdns.RcodeRefused, "malformed-query", nil)
		return
	}
	question := request.Question[0]
	if question.Qclass != mdns.ClassINET || len(question.Name) > 255 {
		reply(mdns.RcodeRefused, "unsupported-question", nil)
		return
	}
	name := map[string]any{"name": question.Name}
	if address, ok := s.policy.ResolveAlias(question.Name); ok {
		switch question.Qtype {
		case mdns.TypeA:
			response.Answer = append(response.Answer, &mdns.A{Hdr: mdns.RR_Header{Name: question.Name,
				Rrtype: mdns.TypeA, Class: mdns.ClassINET, Ttl: 0}, A: net.IP(address.AsSlice())})
			reason := "host-service-alias"
			if _, broker := s.policy.BrokerAt(address); broker {
				reason = "broker-alias"
			}
			reply(mdns.RcodeSuccess, reason, name)
		case mdns.TypeAAAA:
			// IPv4-only data path: an alias has no AAAA record.
			reply(mdns.RcodeSuccess, "ipv6-unavailable", name)
		default:
			reply(mdns.RcodeRefused, "unsupported-type", name)
		}
		return
	}
	// W19A: with the internet off, only a granted name is resolved.
	domainName := ""
	if !s.policy.Internet && s.policy.HasDomains() {
		if normalized := policy.NormalizeDomainName(question.Name); s.policy.DomainNameGranted(normalized) {
			domainName = normalized
		}
	}
	if !s.policy.Internet && domainName == "" {
		// No host resolver call is ever made with internet off, but for a
		// granted name.
		reply(mdns.RcodeRefused, "internet-disabled", name)
		return
	}
	switch question.Qtype {
	case mdns.TypeAAAA:
		// A successful empty answer lets libc resolvers that issue A and AAAA
		// in parallel use the A answer; IPv6 is never advertised.
		reply(mdns.RcodeSuccess, "ipv6-unavailable", map[string]any{"name": question.Name, "answers": 0})
		return
	case mdns.TypeA:
	default:
		reply(mdns.RcodeRefused, "unsupported-type", name)
		return
	}
	select {
	case s.dnsSlots <- struct{}{}:
		defer func() { <-s.dnsSlots }()
	default:
		reply(mdns.RcodeServerFailure, "lookup-budget-exhausted", name)
		return
	}
	resolver := s.resolver
	if resolver == nil {
		resolver = net.DefaultResolver
	}
	timeout := time.Duration(s.policy.DNSTimeoutMillis) * time.Millisecond
	if timeout <= 0 {
		timeout = 3 * time.Second
	}
	parent := s.ctx
	if parent == nil {
		parent = context.Background()
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	lookup := question.Name
	if domainName != "" {
		// The name that was checked, rooted: a trailing dot keeps the host
		// resolver's search domains out (Linux review of #462, F2).
		lookup = domainName + "."
	}
	addresses, err := resolver.LookupNetIP(ctx, "ip4", lookup)
	if err != nil {
		if ctx.Err() != nil {
			reply(mdns.RcodeServerFailure, "lookup-timeout", name)
		} else {
			reply(mdns.RcodeNameError, "lookup-failed", name)
		}
		return
	}
	limit := s.policy.MaxDNSAnswers
	if limit <= 0 || limit > 64 {
		limit = 64
	}
	filtered := 0
	for _, address := range addresses {
		address = address.Unmap()
		// A granted name's answers must pass Authorize's destination
		// checks: no rebinding to the LAN, the host or Koala's ranges.
		if !address.Is4() || (domainName != "" && !s.policy.DomainAddressAllowed(address)) {
			filtered++
			continue
		}
		if len(response.Answer) >= limit {
			break
		}
		response.Answer = append(response.Answer, &mdns.A{Hdr: mdns.RR_Header{Name: question.Name,
			Rrtype: mdns.TypeA, Class: mdns.ClassINET, Ttl: 0}, A: net.IP(address.AsSlice())})
		if domainName != "" {
			s.domainHolds.hold(address, domainName)
		}
	}
	reason := "internet"
	if domainName != "" {
		reason = "domain-grant"
	}
	reply(mdns.RcodeSuccess, reason, map[string]any{"name": question.Name,
		"answers": len(response.Answer), "filtered": filtered})
}
