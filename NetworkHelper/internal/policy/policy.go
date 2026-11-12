package policy

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"regexp"
	"slices"
	"strings"
	"sync"
)

const SchemaVersion = 2

type Protocol string

const (
	TCP Protocol = "tcp"
	UDP Protocol = "udp"
)

// Grant is an explicit destination grant. A host-service grant names one
// final address; a LAN grant names a CIDR on the host's local networks.
type Grant struct {
	Kind     string   `json:"kind"`
	Protocol Protocol `json:"protocol"`
	Address  string   `json:"address,omitempty"`
	CIDR     string   `json:"cidr,omitempty"`
	Port     uint16   `json:"port"`
}

type Alias struct {
	Name         string `json:"name"`
	GuestAddress string `json:"guestAddress"`
	FinalAddress string `json:"finalAddress"`
}

// Broker is a B01A2 broker grant: the guest reaches NAME.broker.koala.internal
// on TCP port 80, and the helper relays the connection to koala-broker over
// its channel instead of dialing anything.
type Broker struct {
	Name         string `json:"name"`
	GuestAddress string `json:"guestAddress"`
}

// BrokerPort is the only port a broker alias answers on (plain HTTP; the
// traffic never leaves the host).
const BrokerPort = 80

var brokerName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)

type Policy struct {
	SchemaVersion      int      `json:"schemaVersion"`
	VMID               string   `json:"vmID"`
	RunID              string   `json:"runID"`
	SpecGeneration     uint64   `json:"specGeneration"`
	RouteRevision      uint64   `json:"routeRevision"`
	Internet           bool     `json:"internet"`
	GuestAddress       string   `json:"guestAddress"`
	GuestMAC           string   `json:"guestMAC"`
	GatewayAddress     string   `json:"gatewayAddress"`
	GatewayMAC         string   `json:"gatewayMAC"`
	ProhibitedPrefixes []string `json:"prohibitedPrefixes"`
	// ProtectedPrefixes (Koala guest/gateway pools, active guests, control
	// endpoints) are never reachable, whatever the grants say.
	ProtectedPrefixes []string `json:"protectedPrefixes"`
	// HostPrefixes are the host's own addresses: only an exact host-service
	// grant reaches them, never a LAN grant.
	HostPrefixes []string  `json:"hostPrefixes"`
	Grants       []Grant   `json:"grants"`
	Aliases      []Alias   `json:"aliases"`
	Publish      []Publish `json:"publish,omitempty"`
	Brokers      []Broker  `json:"brokers,omitempty"`
	// Domains are W19 domain grants (internet off only); omitted when none.
	Domains          []Domain `json:"domains,omitempty"`
	MaxActiveFlows   int      `json:"maxActiveFlows"`
	MaxPendingDials  int      `json:"maxPendingDials,omitempty"`
	MaxDNSAnswers    int      `json:"maxDNSAnswers"`
	DNSTimeoutMillis int      `json:"dnsTimeoutMilliseconds,omitempty"`
	MaxDNSLookups    int      `json:"maxConcurrentLookups,omitempty"`
}

type compiledGrant struct {
	kind     string
	protocol Protocol
	prefix   netip.Prefix // a /32 for host-service
	port     uint16
}

type Compiled struct {
	Policy
	guest      netip.Addr
	gateway    netip.Addr
	prefixes   []netip.Prefix
	protected  []netip.Prefix
	hosts      []netip.Prefix
	grants     []compiledGrant
	aliases    map[netip.Addr]netip.Addr
	dnsAliases map[string]netip.Addr
	brokers    map[netip.Addr]string
	domains    compiledDomains
	digest     string

	mu            sync.RWMutex
	suspended     bool
	routeRevision uint64
}

type Decision struct {
	Allowed       bool   `json:"allowed"`
	Reason        string `json:"reason"`
	Protocol      string `json:"protocol"`
	GuestAddress  string `json:"guestAddress"`
	FinalAddress  string `json:"finalAddress"`
	Port          uint16 `json:"port"`
	RouteRevision uint64 `json:"routeRevision"`
}

func Parse(data []byte) (*Compiled, error) {
	var p Policy
	decoder := json.NewDecoder(strings.NewReader(string(data)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&p); err != nil {
		return nil, fmt.Errorf("decode policy: %w", err)
	}
	var trailing any
	if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
		if err == nil {
			return nil, errors.New("decode policy: trailing value")
		}
		return nil, fmt.Errorf("decode policy trailing value: %w", err)
	}
	return Compile(p)
}

func Compile(p Policy) (*Compiled, error) {
	if p.SchemaVersion != SchemaVersion {
		return nil, fmt.Errorf("unsupported schemaVersion %d", p.SchemaVersion)
	}
	if p.VMID == "" || p.RunID == "" || p.SpecGeneration == 0 || p.RouteRevision == 0 {
		return nil, errors.New("vmID, runID, specGeneration, and routeRevision are required")
	}
	guest, err := parseIPv4(p.GuestAddress)
	if err != nil {
		return nil, fmt.Errorf("guestAddress: %w", err)
	}
	gateway, err := parseIPv4(p.GatewayAddress)
	if err != nil {
		return nil, fmt.Errorf("gatewayAddress: %w", err)
	}
	if p.MaxActiveFlows < 1 || p.MaxActiveFlows > 4096 {
		return nil, errors.New("maxActiveFlows must be between 1 and 4096")
	}
	if p.MaxPendingDials == 0 {
		p.MaxPendingDials = min(p.MaxActiveFlows, 32)
	}
	if p.MaxPendingDials < 1 || p.MaxPendingDials > 256 {
		return nil, errors.New("maxPendingDials must be between 1 and 256")
	}
	if p.MaxDNSAnswers < 1 || p.MaxDNSAnswers > 64 {
		return nil, errors.New("maxDNSAnswers must be between 1 and 64")
	}
	if p.DNSTimeoutMillis == 0 {
		p.DNSTimeoutMillis = 3000
	}
	if p.MaxDNSLookups == 0 {
		p.MaxDNSLookups = 16
	}
	if p.DNSTimeoutMillis < 1 || p.DNSTimeoutMillis > 5000 || p.MaxDNSLookups < 1 || p.MaxDNSLookups > 64 {
		return nil, errors.New("dns timeout must be 1-5000 ms and concurrent lookups 1-64")
	}

	c := &Compiled{
		Policy:        p,
		guest:         guest,
		gateway:       gateway,
		aliases:       make(map[netip.Addr]netip.Addr),
		dnsAliases:    make(map[string]netip.Addr),
		brokers:       make(map[netip.Addr]string),
		routeRevision: p.RouteRevision,
	}
	var err2 error
	if c.prefixes, err2 = parsePrefixes(append(builtinProhibited(), p.ProhibitedPrefixes...), "prohibited"); err2 != nil {
		return nil, err2
	}
	if c.protected, err2 = parsePrefixes(append(builtinNeverGrantable(), p.ProtectedPrefixes...), "protected"); err2 != nil {
		return nil, err2
	}
	if c.hosts, err2 = parsePrefixes(append([]string{"127.0.0.0/8"}, p.HostPrefixes...), "host"); err2 != nil {
		return nil, err2
	}
	seen := map[compiledGrant]bool{}
	for _, grant := range p.Grants {
		compiled, err := c.compileGrant(grant)
		if err != nil {
			return nil, err
		}
		if seen[compiled] {
			return nil, fmt.Errorf("duplicate grant %s %s/%d", grant.Kind, compiled.prefix, grant.Port)
		}
		seen[compiled] = true
		c.grants = append(c.grants, compiled)
	}
	for _, alias := range p.Aliases {
		name := strings.ToLower(strings.TrimSuffix(alias.Name, "."))
		if name == "" || !strings.HasSuffix(name, ".koala.internal") {
			return nil, fmt.Errorf("alias %q must end in .koala.internal", alias.Name)
		}
		guestAddress, err := parseIPv4(alias.GuestAddress)
		if err != nil {
			return nil, fmt.Errorf("alias guestAddress: %w", err)
		}
		finalAddress, err := canonicalAddress(alias.FinalAddress)
		if err != nil {
			return nil, fmt.Errorf("alias finalAddress: %w", err)
		}
		if _, exists := c.aliases[guestAddress]; exists {
			return nil, fmt.Errorf("duplicate guest alias address %s", guestAddress)
		}
		if _, exists := c.dnsAliases[name]; exists {
			return nil, fmt.Errorf("duplicate alias name %s", name)
		}
		c.aliases[guestAddress] = finalAddress
		c.dnsAliases[name] = guestAddress
	}

	if len(p.Brokers) > 8 {
		return nil, errors.New("at most 8 broker grants")
	}
	for _, broker := range p.Brokers {
		if !brokerName.MatchString(broker.Name) {
			return nil, fmt.Errorf("broker name %q is invalid", broker.Name)
		}
		guestAddress, err := parseIPv4(broker.GuestAddress)
		if err != nil {
			return nil, fmt.Errorf("broker guestAddress: %w", err)
		}
		if guestAddress == guest || guestAddress == gateway {
			return nil, fmt.Errorf("broker guestAddress %s collides with the guest or gateway", guestAddress)
		}
		name := strings.ToLower(broker.Name) + ".broker.koala.internal"
		if _, exists := c.aliases[guestAddress]; exists {
			return nil, fmt.Errorf("duplicate guest alias address %s", guestAddress)
		}
		if _, exists := c.brokers[guestAddress]; exists {
			return nil, fmt.Errorf("duplicate guest alias address %s", guestAddress)
		}
		if _, exists := c.dnsAliases[name]; exists {
			return nil, fmt.Errorf("duplicate alias name %s", name)
		}
		c.brokers[guestAddress] = broker.Name
		c.dnsAliases[name] = guestAddress
	}

	if err := validatePublish(p.Publish); err != nil {
		return nil, err
	}
	if err := c.compileDomains(p); err != nil {
		return nil, err
	}

	canonical, err := json.Marshal(p)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(canonical)
	c.digest = hex.EncodeToString(sum[:])
	return c, nil
}

// compileGrant canonicalizes one grant and refuses destinations no grant
// may name: protected and never-grantable ranges, and (for LAN) loopback.
// Host addresses inside a LAN are excluded per dial by Authorize.
func (c *Compiled) compileGrant(grant Grant) (compiledGrant, error) {
	if grant.Protocol != TCP && grant.Protocol != UDP {
		return compiledGrant{}, fmt.Errorf("unsupported protocol %q", grant.Protocol)
	}
	if grant.Port == 0 {
		return compiledGrant{}, errors.New("grant port must be nonzero")
	}
	switch grant.Kind {
	case "host-service":
		if grant.CIDR != "" {
			return compiledGrant{}, errors.New("a host-service grant names an address, not a CIDR")
		}
		address, err := parseIPv4(grant.Address)
		if err != nil {
			return compiledGrant{}, fmt.Errorf("grant address %q: %w", grant.Address, err)
		}
		if containedIn(c.protected, address) {
			return compiledGrant{}, fmt.Errorf("grant address %s is protected", address)
		}
		return compiledGrant{grant.Kind, grant.Protocol, netip.PrefixFrom(address, 32), grant.Port}, nil
	case "lan":
		if grant.Address != "" {
			return compiledGrant{}, errors.New("a LAN grant names a CIDR, not an address")
		}
		prefix, err := netip.ParsePrefix(grant.CIDR)
		if err != nil || !prefix.Addr().Is4() || prefix != prefix.Masked() {
			return compiledGrant{}, fmt.Errorf("grant cidr %q must be a canonical IPv4 prefix", grant.CIDR)
		}
		// A LAN usually contains the host's own address; that address is
		// excluded at dial time instead. Protected, never-grantable and
		// loopback ranges may not overlap a LAN grant at all.
		loopback := netip.MustParsePrefix("127.0.0.0/8")
		for _, forbidden := range append(append([]netip.Prefix{}, c.protected...), loopback) {
			if forbidden.Overlaps(prefix) {
				return compiledGrant{}, fmt.Errorf("LAN grant %s overlaps %s", prefix, forbidden)
			}
		}
		return compiledGrant{grant.Kind, grant.Protocol, prefix, grant.Port}, nil
	default:
		return compiledGrant{}, fmt.Errorf("unsupported grant kind %q", grant.Kind)
	}
}

func (c *Compiled) Digest() string                { return c.digest }
func (c *Compiled) UseControlDigest(value string) { c.digest = value }
func (c *Compiled) GuestIP() netip.Addr           { return c.guest }
func (c *Compiled) GatewayIP() netip.Addr         { return c.gateway }
func (c *Compiled) CurrentRouteRevision() uint64 {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.routeRevision
}

func (c *Compiled) ResolveAlias(name string) (netip.Addr, bool) {
	address, ok := c.dnsAliases[strings.ToLower(strings.TrimSuffix(name, "."))]
	return address, ok
}

// BrokerAt reports the broker grant whose alias is this guest-side address.
func (c *Compiled) BrokerAt(address netip.Addr) (string, bool) {
	name, ok := c.brokers[address.Unmap()]
	return name, ok
}

func (c *Compiled) Translate(address netip.Addr) netip.Addr {
	address = address.Unmap()
	if translated, ok := c.aliases[address]; ok {
		return translated
	}
	return address
}

func (c *Compiled) Suspend() {
	c.mu.Lock()
	c.suspended = true
	c.mu.Unlock()
}

// Resume installs the environment of a newer route revision. Grants are
// rechecked against the new protected and host sets: a grant that has
// become invalid fails the resume (fail closed) rather than staying usable.
func (c *Compiled) Resume(routeRevision uint64, prohibited, protected, hosts []string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if routeRevision <= c.routeRevision {
		return fmt.Errorf("route revision %d is not newer than %d", routeRevision, c.routeRevision)
	}
	prefixes, err := parsePrefixes(append(builtinProhibited(), prohibited...), "prohibited")
	if err != nil {
		return err
	}
	protectedPrefixes, err := parsePrefixes(append(builtinNeverGrantable(), protected...), "protected")
	if err != nil {
		return err
	}
	hostPrefixes, err := parsePrefixes(append([]string{"127.0.0.0/8"}, hosts...), "host")
	if err != nil {
		return err
	}
	next := &Compiled{protected: protectedPrefixes, hosts: hostPrefixes}
	for _, grant := range c.Grants {
		if _, err := next.compileGrant(grant); err != nil {
			return fmt.Errorf("grant no longer valid under route revision %d: %w", routeRevision, err)
		}
	}
	c.prefixes, c.protected, c.hosts = prefixes, protectedPrefixes, hostPrefixes
	c.routeRevision = routeRevision
	c.suspended = false
	return nil
}

func (c *Compiled) Authorize(protocol Protocol, guestAddress netip.Addr, port uint16, observedRevision uint64) Decision {
	finalAddress := c.Translate(guestAddress)
	decision := Decision{
		Protocol: protocolString(protocol), GuestAddress: guestAddress.String(), FinalAddress: finalAddress.String(),
		Port: port, RouteRevision: observedRevision,
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if c.suspended {
		decision.Reason = "route-uncertain"
		return decision
	}
	if observedRevision != c.routeRevision {
		decision.Reason = "stale-route-revision"
		return decision
	}
	if protocol != TCP && protocol != UDP {
		decision.Reason = "unsupported-protocol"
		return decision
	}
	if !finalAddress.IsValid() || finalAddress.Is6() {
		decision.Reason = "unsupported-ipv6"
		return decision
	}
	// A broker alias sits in the protected alias pool and is never dialed:
	// TCP to its one port is relayed to koala-broker; anything else to it is
	// denied here, before the generic checks.
	if _, ok := c.brokers[finalAddress]; ok {
		if protocol == TCP && port == BrokerPort {
			decision.Allowed = true
			decision.Reason = "broker"
		} else {
			decision.Reason = "broker-port"
		}
		return decision
	}
	if containedIn(c.protected, finalAddress) {
		decision.Reason = "protected-prefix"
		return decision
	}
	for _, grant := range c.grants {
		if grant.kind == "host-service" && grant.protocol == protocol && grant.port == port &&
			grant.prefix.Addr() == finalAddress {
			decision.Allowed = true
			decision.Reason = "host-service-grant"
			return decision
		}
	}
	if !containedIn(c.hosts, finalAddress) {
		for _, grant := range c.grants {
			if grant.kind == "lan" && grant.protocol == protocol && grant.port == port &&
				grant.prefix.Contains(finalAddress) {
				decision.Allowed = true
				decision.Reason = "lan-grant"
				return decision
			}
		}
	}
	if containedIn(c.hosts, finalAddress) {
		decision.Reason = "host-address"
		return decision
	}
	for _, prefix := range c.prefixes {
		if prefix.Contains(finalAddress) {
			decision.Reason = "prohibited-prefix"
			return decision
		}
	}
	if !finalAddress.IsGlobalUnicast() {
		decision.Reason = "non-global-unicast"
		return decision
	}
	if !c.Internet {
		// W19: a TCP port some domain grant has is a candidate; the session
		// allows it only for a held address and a granted name it reads.
		if protocol == TCP && c.domains.ports[port] {
			decision.Allowed = true
			decision.Reason = DomainCandidate
			return decision
		}
		decision.Reason = "internet-disabled"
		return decision
	}
	decision.Allowed = true
	decision.Reason = "internet"
	return decision
}

func canonicalAddress(raw string) (netip.Addr, error) {
	address, err := netip.ParseAddr(raw)
	if err != nil {
		return netip.Addr{}, err
	}
	return address.Unmap(), nil
}

func parseIPv4(raw string) (netip.Addr, error) {
	address, err := canonicalAddress(raw)
	if err != nil {
		return netip.Addr{}, err
	}
	if !address.Is4() {
		return netip.Addr{}, errors.New("IPv4 address required")
	}
	return address, nil
}

func protocolString(protocol Protocol) string { return string(protocol) }

// builtinProhibited are private and documentation ranges: denied unless a
// matching grant names them.
func builtinProhibited() []string {
	return slices.Clone([]string{
		"10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
		"172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
		"192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
	})
}

// builtinNeverGrantable are ranges no grant may name: unspecified,
// link-local (including metadata), multicast and reserved/broadcast.
func builtinNeverGrantable() []string {
	return slices.Clone([]string{"0.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4", "240.0.0.0/4"})
}

func parsePrefixes(raw []string, label string) ([]netip.Prefix, error) {
	prefixes := make([]netip.Prefix, 0, len(raw))
	for _, value := range raw {
		prefix, err := netip.ParsePrefix(value)
		if err != nil {
			return nil, fmt.Errorf("%s prefix %q: %w", label, value, err)
		}
		if prefix.Addr().Is4In6() {
			prefix = netip.PrefixFrom(prefix.Addr().Unmap(), max(0, prefix.Bits()-96))
		}
		prefixes = append(prefixes, prefix.Masked())
	}
	return prefixes, nil
}

func containedIn(prefixes []netip.Prefix, address netip.Addr) bool {
	for _, prefix := range prefixes {
		if prefix.Contains(address) {
			return true
		}
	}
	return false
}
