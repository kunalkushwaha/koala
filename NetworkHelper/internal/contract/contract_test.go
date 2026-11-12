package contract

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"testing"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

func validActivation() Activation {
	return Activation{SchemaVersion: 2, PolicySchemaVersion: 2, VMID: "vm-1", RunID: "run-1",
		SpecGeneration: 1, RouteRevision: 1,
		PolicyDigest:       "sha256:" + strings.Repeat("3", 64),
		Guest:              Endpoint{IPv4: "192.168.127.2", MAC: "5a:94:ef:e4:0c:ee"},
		Gateway:            Endpoint{IPv4: "192.168.127.1", MAC: "5a:94:ef:e4:0c:dd"},
		ProhibitedPrefixes: []string{"0.0.0.0/0"},
		Grants:             []Grant{{Kind: "host-service", Protocol: "tcp", Address: "127.0.0.1", Port: 443}},
		DNS:                DNS{MaxAnswers: 64, QueryTimeoutMillis: 3000, MaxConcurrentLookups: 16},
		Quotas:             Quotas{MaxFlows: 8, MaxPendingDials: 2},
		Descriptors:        map[string]int{"packet-socket": 3, "network-lifecycle": 4}}
}

func TestActivationBindsIdentityDescriptorsAndDigest(t *testing.T) {
	activation := validActivation()
	raw, _ := json.Marshal(activation)
	decoded, compiled, err := ReadActivation(bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	if decoded.RunID != "run-1" || compiled.RunID != "run-1" || compiled.Digest() != activation.PolicyDigest {
		t.Fatalf("identity or digest changed: %#v %#v", decoded, compiled)
	}
	activation.Descriptors["packet-socket"] = 9
	raw, _ = json.Marshal(activation)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
		t.Fatal("descriptor substitution accepted")
	}
}

func TestEventWriterOwnsSequenceAndRunIdentity(t *testing.T) {
	var output bytes.Buffer
	writer := NewEventWriter(&output, "run-host", 1)
	_, err := writer.Write([]byte(`{"kind":"ready","runID":"guest","routeRevision":1}` + "\n"))
	if err != nil {
		t.Fatal(err)
	}
	var event map[string]any
	if err := json.Unmarshal(output.Bytes(), &event); err != nil {
		t.Fatal(err)
	}
	if event["runId"] != "run-host" || event["sequence"] != float64(1) {
		t.Fatalf("event identity not host-owned: %#v", event)
	}
}

// S01C3: a denial decided at the new revision but written before "resumed"
// keeps the acknowledged envelope revision; only "resumed" advances it.
func TestOnlyResumedAdvancesTheEnvelopeRevision(t *testing.T) {
	var output bytes.Buffer
	writer := NewEventWriter(&output, "run-host", 3)
	for _, line := range []string{
		`{"kind":"dial-decision","allowed":false,"reason":"prohibited","routeRevision":4}`,
		`{"kind":"flow-close","id":7}`,
		`{"kind":"resumed","routeRevision":4}`,
		`{"kind":"flow-open","id":8}`,
	} {
		if _, err := writer.Write([]byte(line + "\n")); err != nil {
			t.Fatal(err)
		}
	}
	var revisions []float64
	decoder := json.NewDecoder(&output)
	for decoder.More() {
		var event map[string]any
		if err := decoder.Decode(&event); err != nil {
			t.Fatal(err)
		}
		revisions = append(revisions, event["routeRevision"].(float64))
	}
	if len(revisions) != 4 || revisions[0] != 3 || revisions[1] != 3 || revisions[2] != 4 || revisions[3] != 4 {
		t.Fatalf("envelope revisions %v, want [3 3 4 4]", revisions)
	}
}

// S01A1: the frozen v2 fixture decodes with unknown fields disallowed and
// compiles, including its LAN grant and internet flag.
func TestFrozenV2FixtureDecodesAndCompiles(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/contracts/fixtures/network/valid/activation.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixture struct {
		Instance json.RawMessage `json:"instance"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	activation, compiled, err := ReadActivation(bytes.NewReader(fixture.Instance))
	if err != nil {
		t.Fatal(err)
	}
	if activation.Internet || compiled.Internet || len(activation.Grants) != 2 || activation.Grants[1].Kind != "lan" {
		t.Fatalf("fixture decoded wrongly: %+v", activation)
	}
	for _, name := range []string{"lan-grant-with-address.json", "peer-grant.json"} {
		raw, _ := os.ReadFile("../../../docs/contracts/fixtures/network/invalid/" + name)
		_ = json.Unmarshal(raw, &fixture)
		if _, _, err := ReadActivation(bytes.NewReader(fixture.Instance)); err == nil {
			t.Fatalf("%s accepted by the helper", name)
		}
	}
}

// S01B1: the helper re-validates every publish rule on its own.
func TestActivationRevalidatesPublication(t *testing.T) {
	good := validActivation()
	good.Publish = []Publish{
		{Protocol: "tcp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 8080, GuestPort: 80},
		{Protocol: "tcp", Scope: "loopback", HostAddress: "::1", HostPort: 8080, GuestPort: 80},
		{Protocol: "udp", Scope: "lan", HostAddress: "0.0.0.0", HostPort: 8080, GuestPort: 53},
		{Protocol: "tcp", Scope: "lan", HostAddress: "192.168.1.20", HostPort: 0, GuestPort: 22},
	}
	raw, _ := json.Marshal(good)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err != nil {
		t.Fatal(err)
	}
	for name, entry := range map[string]Publish{
		"loopback scope, LAN address": {Protocol: "tcp", Scope: "loopback", HostAddress: "192.168.1.20", HostPort: 1, GuestPort: 1},
		"implicit wildcard":           {Protocol: "tcp", Scope: "loopback", HostAddress: "0.0.0.0", HostPort: 1, GuestPort: 1},
		"lan scope, loopback":         {Protocol: "tcp", Scope: "lan", HostAddress: "127.0.0.1", HostPort: 1, GuestPort: 1},
		"missing scope":               {Protocol: "tcp", HostAddress: "127.0.0.1", HostPort: 1, GuestPort: 1},
		"link-local":                  {Protocol: "tcp", Scope: "lan", HostAddress: "169.254.1.1", HostPort: 1, GuestPort: 1},
		"multicast":                   {Protocol: "udp", Scope: "lan", HostAddress: "224.0.0.251", HostPort: 1, GuestPort: 1},
		"broadcast":                   {Protocol: "udp", Scope: "lan", HostAddress: "255.255.255.255", HostPort: 1, GuestPort: 1},
		"zero network":                {Protocol: "tcp", Scope: "lan", HostAddress: "0.1.2.3", HostPort: 1, GuestPort: 1},
		"ipv6 wildcard":               {Protocol: "tcp", Scope: "lan", HostAddress: "::", HostPort: 1, GuestPort: 1},
		"ipv6 global":                 {Protocol: "tcp", Scope: "lan", HostAddress: "2001:db8::1", HostPort: 1, GuestPort: 1},
		"mapped":                      {Protocol: "tcp", Scope: "loopback", HostAddress: "::ffff:127.0.0.1", HostPort: 1, GuestPort: 1},
		"hostname":                    {Protocol: "tcp", Scope: "loopback", HostAddress: "localhost", HostPort: 1, GuestPort: 1},
		"non-canonical":               {Protocol: "tcp", Scope: "loopback", HostAddress: "127.000.0.1", HostPort: 1, GuestPort: 1},
		"zero guest port":             {Protocol: "tcp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 1, GuestPort: 0},
		"protocol":                    {Protocol: "sctp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 1, GuestPort: 1},
	} {
		activation := validActivation()
		activation.Publish = []Publish{entry}
		raw, _ := json.Marshal(activation)
		if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	for name, pair := range map[string][2]Publish{
		"same address":             {{Protocol: "tcp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 9, GuestPort: 1}, {Protocol: "tcp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 9, GuestPort: 2}},
		"wildcard over a specific": {{Protocol: "udp", Scope: "loopback", HostAddress: "127.0.0.1", HostPort: 9, GuestPort: 1}, {Protocol: "udp", Scope: "lan", HostAddress: "0.0.0.0", HostPort: 9, GuestPort: 2}},
	} {
		activation := validActivation()
		activation.Publish = pair[:]
		raw, _ := json.Marshal(activation)
		if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
			t.Errorf("%s overlap accepted", name)
		}
	}
	tooMany := validActivation()
	for i := 0; i < 65; i++ {
		tooMany.Publish = append(tooMany.Publish, Publish{Protocol: "tcp", Scope: "loopback",
			HostAddress: "127.0.0.1", HostPort: 0, GuestPort: 1})
	}
	raw, _ = json.Marshal(tooMany)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
		t.Error("65 publications accepted")
	}
}

// W17C: counters keep their kind and their four figures as detail.
func TestEventWriterPassesCounters(t *testing.T) {
	var output bytes.Buffer
	writer := NewEventWriter(&output, "run-host", 1)
	line := `{"kind":"counters","at":"x","guestSentBytes":10,"guestReceivedBytes":20,"guestSentPackets":1,"guestReceivedPackets":2}`
	if _, err := writer.Write([]byte(line + "\n")); err != nil {
		t.Fatal(err)
	}
	var event map[string]any
	if err := json.Unmarshal(output.Bytes(), &event); err != nil {
		t.Fatal(err)
	}
	detail, _ := event["detail"].(map[string]any)
	if event["kind"] != "counters" || len(detail) != 4 || detail["guestReceivedBytes"] != float64(20) {
		t.Fatalf("counters event changed on the way out: %#v", event)
	}
}

// W19A: domain grants in the activation, with the internet off only.
func TestActivationCarriesDomainGrantsOnlyWithTheInternetOff(t *testing.T) {
	activation := validActivation()
	activation.Domains = []policy.Domain{{Name: "pypi.org", Port: 443}, {Name: "*.example.com", Port: 443}}
	raw, _ := json.Marshal(activation)
	if !strings.Contains(string(raw), `"domains":[{"name":"pypi.org","port":443}`) {
		t.Fatalf("encoded as %s", raw)
	}
	_, compiled, err := ReadActivation(bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	if !compiled.HasDomains() || !compiled.DomainGranted("a.example.com", 443) {
		t.Fatal("domains not compiled")
	}
	activation.Internet = true
	raw, _ = json.Marshal(activation)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
		t.Fatal("domains with the internet on accepted")
	}
	activation.Internet = false
	activation.Domains = []policy.Domain{{Name: "*.com", Port: 443}}
	raw, _ = json.Marshal(activation)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil {
		t.Fatal("a wildcard top-level domain accepted")
	}
	// F4: a public suffix is refused where the activation is read.
	activation.Domains = []policy.Domain{{Name: "*.co.uk", Port: 443}}
	raw, _ = json.Marshal(activation)
	if _, _, err := ReadActivation(bytes.NewReader(raw)); err == nil || !strings.Contains(err.Error(), `"*.co.uk" is a public suffix`) {
		t.Fatalf("a public-suffix wildcard: %v", err)
	}
	// Without domains, the field is omitted.
	raw, _ = json.Marshal(validActivation())
	if strings.Contains(string(raw), "domains") {
		t.Fatalf("empty domains encoded: %s", raw)
	}
}
