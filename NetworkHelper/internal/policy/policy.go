package policy

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"slices"
	"strings"
	"sync"
)

const SchemaVersion = 1

type Protocol string

const (
	TCP Protocol = "tcp"
	UDP Protocol = "udp"
)

type Grant struct {
	Kind     string   `json:"kind"`
	Protocol Protocol `json:"protocol"`
	Address  string   `json:"address"`
	Port     uint16   `json:"port"`
}

type Alias struct {
	Name         string `json:"name"`
	GuestAddress string `json:"guestAddress"`
	FinalAddress string `json:"finalAddress"`
}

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
	Grants             []Grant  `json:"grants"`
	Aliases            []Alias  `json:"aliases"`
	MaxActiveFlows     int      `json:"maxActiveFlows"`
	MaxPendingDials    int      `json:"maxPendingDials,omitempty"`
	MaxDNSAnswers      int      `json:"maxDNSAnswers"`
}

type compiledGrant struct {
	protocol Protocol
	address  netip.Addr
	port     uint16
}

type Compiled struct {
	Policy
	guest      netip.Addr
	gateway    netip.Addr
	prefixes   []netip.Prefix
	grants     []compiledGrant
	aliases    map[netip.Addr]netip.Addr
	dnsAliases map[string]netip.Addr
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

	c := &Compiled{
		Policy:        p,
		guest:         guest,
		gateway:       gateway,
		aliases:       make(map[netip.Addr]netip.Addr),
		dnsAliases:    make(map[string]netip.Addr),
		routeRevision: p.RouteRevision,
	}
	for _, raw := range append(builtinProhibited(), p.ProhibitedPrefixes...) {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return nil, fmt.Errorf("prohibited prefix %q: %w", raw, err)
		}
		prefix = prefix.Masked()
		if prefix.Addr().Is4In6() {
			prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96).Masked()
		}
		c.prefixes = append(c.prefixes, prefix)
	}
	for _, grant := range p.Grants {
		if grant.Kind != "host-service" {
			return nil, fmt.Errorf("unsupported grant kind %q", grant.Kind)
		}
		if grant.Protocol != TCP && grant.Protocol != UDP {
			return nil, fmt.Errorf("unsupported protocol %q", grant.Protocol)
		}
		if grant.Port == 0 {
			return nil, errors.New("grant port must be nonzero")
		}
		address, err := canonicalAddress(grant.Address)
		if err != nil {
			return nil, fmt.Errorf("grant address %q: %w", grant.Address, err)
		}
		c.grants = append(c.grants, compiledGrant{grant.Protocol, address, grant.Port})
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

	canonical, err := json.Marshal(p)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(canonical)
	c.digest = hex.EncodeToString(sum[:])
	return c, nil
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

func (c *Compiled) Resume(routeRevision uint64, prohibited []string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if routeRevision <= c.routeRevision {
		return fmt.Errorf("route revision %d is not newer than %d", routeRevision, c.routeRevision)
	}
	prefixes := make([]netip.Prefix, 0, len(builtinProhibited())+len(prohibited))
	for _, raw := range append(builtinProhibited(), prohibited...) {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return fmt.Errorf("prohibited prefix %q: %w", raw, err)
		}
		prefixes = append(prefixes, prefix.Masked())
	}
	c.prefixes = prefixes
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
	for _, grant := range c.grants {
		if grant.protocol == protocol && grant.address == finalAddress && grant.port == port {
			decision.Allowed = true
			decision.Reason = "host-service-grant"
			return decision
		}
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

func builtinProhibited() []string {
	return slices.Clone([]string{
		"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
		"169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
		"192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
		"224.0.0.0/4", "240.0.0.0/4",
	})
}
