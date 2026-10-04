package policy

import (
	"net/netip"
	"testing"
)

// S01A1: the policy parser never panics, and anything it accepts keeps the
// protected invariant.
func FuzzParse(f *testing.F) {
	for _, seed := range []string{
		`{"schemaVersion":2,"vmID":"v","runID":"r","specGeneration":1,"routeRevision":1,"internet":true,"guestAddress":"192.168.127.2","guestMAC":"5a:94:ef:e4:0c:ee","gatewayAddress":"192.168.127.1","gatewayMAC":"5a:94:ef:e4:0c:dd","prohibitedPrefixes":[],"protectedPrefixes":["10.88.0.0/16"],"hostPrefixes":[],"grants":[{"kind":"lan","protocol":"tcp","cidr":"192.168.1.0/24","port":22}],"aliases":[],"maxActiveFlows":4,"maxDNSAnswers":4}`,
		`{"schemaVersion":2,"grants":[{"kind":"lan","protocol":"tcp","cidr":"10.0.0.0/8","port":22}]}`,
		`{"schemaVersion":2,"protectedPrefixes":["::ffff:0:0/96"]}`,
		`{}`, `[]`, `{"schemaVersion":2,"grants":[{"kind":"host-service","address":"::ffff:169.254.169.254"}]}`,
	} {
		f.Add([]byte(seed))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		compiled, err := Parse(data)
		if err != nil {
			return
		}
		for _, raw := range []string{"10.88.0.7", "169.254.169.254", "224.0.0.1", "0.0.0.1"} {
			address := netip.MustParseAddr(raw)
			if containedIn(compiled.protected, address) {
				if d := compiled.Authorize(TCP, address, 22, compiled.CurrentRouteRevision()); d.Allowed {
					t.Fatalf("protected %s allowed", raw)
				}
			}
		}
	})
}
