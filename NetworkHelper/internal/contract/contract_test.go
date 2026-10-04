package contract

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"testing"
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
