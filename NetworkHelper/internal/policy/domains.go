package policy

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"

	"github.com/koala-vm/koala/networkhelper/internal/publicsuffix"
)

// Domain is a W19 domain grant: with the internet off, the guest may open
// TCP connections on Port to the addresses Name resolves to, when the
// connection's TLS server name is Name. Name is exact, or "*.suffix" for any
// subdomain of suffix (never suffix itself), and never a public suffix.
type Domain struct {
	Name string `json:"name"`
	Port uint16 `json:"port"`
}

// DomainCandidate is Authorize's reason for a connection a domain grant may
// allow: the session must still check the address and the name.
const DomainCandidate = "domain-candidate"

// MaxDomains bounds the activation's domain entries (one per name and port).
const MaxDomains = 256

type domainKey struct {
	name string
	port uint16
}

type compiledDomains struct {
	exact    map[domainKey]bool
	suffixes map[domainKey]bool // ".example.com" for "*.example.com"
	ports    map[uint16]bool
	names    map[string]bool // every exact name and "*.suffix", any port
}

func (c *Compiled) compileDomains(p Policy) error {
	c.domains = compiledDomains{exact: map[domainKey]bool{}, suffixes: map[domainKey]bool{},
		ports: map[uint16]bool{}, names: map[string]bool{}}
	if len(p.Domains) == 0 {
		return nil
	}
	if p.Internet {
		return errors.New("domain grants need the internet off")
	}
	if len(p.Domains) > MaxDomains {
		return fmt.Errorf("at most %d domain grants", MaxDomains)
	}
	for _, domain := range p.Domains {
		if domain.Port == 0 {
			return fmt.Errorf("domain %q: port must be nonzero", domain.Name)
		}
		name, wildcard := domain.Name, false
		if strings.HasPrefix(name, "*.") {
			name, wildcard = name[2:], true
		}
		if !canonicalHostName(name) {
			return fmt.Errorf("domain %q is not a canonical host name", domain.Name)
		}
		if why := publicSuffixProblem(name, wildcard); why != "" {
			return fmt.Errorf("domain %q %s: grant a host under it", domain.Name, why)
		}
		key := domainKey{name, domain.Port}
		target := c.domains.exact
		if wildcard {
			key = domainKey{"." + name, domain.Port}
			target = c.domains.suffixes
		}
		if target[key] {
			return fmt.Errorf("duplicate domain grant %s/%d", domain.Name, domain.Port)
		}
		target[key] = true
		c.domains.ports[domain.Port] = true
		c.domains.names[domain.Name] = true
	}
	return nil
}

// publicSuffixProblem refuses a grant that would cover names other people
// register (W19A F4): an exact name or a *.suffix that is itself a public
// suffix (co.uk, github.io), or a *.suffix with a public suffix under it
// (*.amazonaws.com covers s3.amazonaws.com, so every bucket). Both the PSL's
// ICANN and private sections count. It returns "" when the grant is fine.
func publicSuffixProblem(name string, wildcard bool) string {
	if suffix, _ := publicsuffix.PublicSuffix(name); suffix == name {
		return "is a public suffix"
	}
	if wildcard && publicsuffix.HasRuleBelow(name) {
		return "covers a public suffix"
	}
	return ""
}

// canonicalHostName: lowercase LDH labels of 1-63 characters, not starting
// or ending with '-', at least two labels, at most 253 characters, no
// trailing dot, and a last label with a letter (never all digits, RFC 3696),
// so an IPv4 literal is never a name.
func canonicalHostName(name string) bool {
	if len(name) == 0 || len(name) > 253 {
		return false
	}
	labels := strings.Split(name, ".")
	if len(labels) < 2 {
		return false
	}
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for i := 0; i < len(label); i++ {
			ch := label[i]
			if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-') {
				return false
			}
		}
	}
	last := labels[len(labels)-1]
	return strings.IndexFunc(last, func(r rune) bool { return r >= 'a' && r <= 'z' }) >= 0
}

// NormalizeDomainName lowercases a guest-supplied name and drops one
// trailing dot; it returns "" for a name that is not a host name.
func NormalizeDomainName(raw string) string {
	name := strings.ToLower(strings.TrimSuffix(raw, "."))
	if !canonicalHostName(name) {
		return ""
	}
	return name
}

// HasDomains reports whether the policy has any domain grant.
func (c *Compiled) HasDomains() bool { return len(c.domains.ports) > 0 }

// DomainGranted reports whether a normalized name is granted on port.
func (c *Compiled) DomainGranted(name string, port uint16) bool {
	if name == "" {
		return false
	}
	if c.domains.exact[domainKey{name, port}] {
		return true
	}
	for i := 0; i < len(name); i++ {
		if name[i] == '.' && c.domains.suffixes[domainKey{name[i:], port}] {
			return true
		}
	}
	return false
}

// DomainNameGranted reports whether a normalized name is granted on any
// port: the helper then resolves it.
func (c *Compiled) DomainNameGranted(name string) bool {
	if name == "" {
		return false
	}
	for port := range c.domains.ports {
		if c.DomainGranted(name, port) {
			return true
		}
	}
	return false
}

// DomainAddressAllowed applies Authorize's destination checks to an address
// a granted name resolved to: an answer that fails them is never given to
// the guest (no DNS rebinding to the LAN, the host or Koala's ranges).
func (c *Compiled) DomainAddressAllowed(address netip.Addr) bool {
	address = address.Unmap()
	if !address.Is4() || !address.IsGlobalUnicast() {
		return false
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if _, broker := c.brokers[address]; broker {
		return false
	}
	return !containedIn(c.protected, address) && !containedIn(c.hosts, address) && !containedIn(c.prefixes, address)
}
