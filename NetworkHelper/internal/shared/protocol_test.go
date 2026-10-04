package shared

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

func testPolicy(runID string) policy.Policy {
	return policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm-" + runID, RunID: runID,
		SpecGeneration: 1, RouteRevision: 1, Internet: false,
		GuestAddress: "192.168.127.2", GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd",
		Grants:         []policy.Grant{{Kind: "host-service", Protocol: policy.TCP, Address: "127.0.0.1", Port: 1234}},
		MaxActiveFlows: 8, MaxDNSAnswers: 4,
	}
}

func manifestJSON(items []ManifestItem) []byte {
	data, _ := json.Marshal(Manifest{SchemaVersion: 1, Sessions: items})
	return data
}

func TestManifestBindsUniqueDescriptorAndRunIdentity(t *testing.T) {
	items := []ManifestItem{
		{SessionID: "run-a", PacketFD: 10, Policy: testPolicy("run-a")},
		{SessionID: "run-b", PacketFD: 11, Policy: testPolicy("run-b")},
	}
	compiled, err := ParseManifest(manifestJSON(items), 2)
	if err != nil || len(compiled) != 2 {
		t.Fatalf("valid manifest rejected: %v", err)
	}
	items[1].PacketFD = 10
	if _, err := ParseManifest(manifestJSON(items), 2); err == nil || !strings.Contains(err.Error(), "duplicate packet") {
		t.Fatalf("duplicate descriptor accepted: %v", err)
	}
	items[1].PacketFD = 11
	items[1].SessionID = "wrong"
	if _, err := ParseManifest(manifestJSON(items), 2); err == nil || !strings.Contains(err.Error(), "policy runID") {
		t.Fatalf("cross-session identity accepted: %v", err)
	}
}

func TestManifestAndControlAreStrict(t *testing.T) {
	raw := manifestJSON([]ManifestItem{{SessionID: "run-a", PacketFD: 10, Policy: testPolicy("run-a")}})
	raw = append(raw, []byte(` {"extra":true}`)...)
	if _, err := ParseManifest(raw, 1); err == nil {
		t.Fatal("trailing manifest accepted")
	}
	known := map[string]struct{}{"run-a": {}}
	if _, err := ParseControl([]byte(`{"schemaVersion":1,"sessionID":"run-b","command":"close"}`), known); err == nil {
		t.Fatal("unknown session accepted")
	}
	if _, err := ParseControl([]byte(`{"schemaVersion":1,"sessionID":"run-a","command":"replace-policy"}`), known); err == nil {
		t.Fatal("unsupported command accepted")
	}
}

func TestEventMuxAddsHostSelectedIdentity(t *testing.T) {
	var output bytes.Buffer
	mux := NewEventMux(&output)
	input := []byte(`{"kind":"ready","sessionID":"guest-value"}` + "\n")
	if _, err := mux.Writer("host-run").Write(input); err != nil {
		t.Fatal(err)
	}
	var event map[string]any
	if err := json.Unmarshal(output.Bytes(), &event); err != nil {
		t.Fatal(err)
	}
	if event["sessionID"] != "host-run" || event["kind"] != "ready" {
		t.Fatalf("unexpected event: %#v", event)
	}
}
