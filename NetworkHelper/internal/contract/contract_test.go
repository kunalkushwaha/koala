package contract

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func validActivation() Activation {
	return Activation{SchemaVersion: 1, PolicySchemaVersion: 1, VMID: "vm-1", RunID: "run-1",
		SpecGeneration: 1, RouteRevision: 1,
		PolicyDigest:       "sha256:" + strings.Repeat("3", 64),
		Guest:              Endpoint{IPv4: "192.168.127.2", MAC: "5a:94:ef:e4:0c:ee"},
		Gateway:            Endpoint{IPv4: "192.168.127.1", MAC: "5a:94:ef:e4:0c:dd"},
		ProhibitedPrefixes: []string{"0.0.0.0/0"},
		Grants:             []Grant{{Protocol: "tcp", Address: "127.0.0.1", Port: 443}},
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
