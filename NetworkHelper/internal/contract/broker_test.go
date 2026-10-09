package contract

import (
	"bytes"
	"encoding/json"
	"testing"
)

// B01A2: the broker-channel role is present exactly when brokers are.
func TestBrokerChannelDescriptorRole(t *testing.T) {
	read := func(a Activation) error {
		raw, _ := json.Marshal(a)
		_, _, err := ReadActivation(bytes.NewReader(raw))
		return err
	}
	withBrokers := validActivation()
	withBrokers.Brokers = []Broker{{Name: "openai", GuestAddress: "198.19.0.2"}}
	withBrokers.Descriptors = map[string]int{"packet-socket": 3, "network-lifecycle": 4, "broker-channel": 5}
	if err := read(withBrokers); err != nil {
		t.Fatalf("broker activation refused: %v", err)
	}
	missing := validActivation()
	missing.Brokers = withBrokers.Brokers
	if read(missing) == nil {
		t.Fatal("brokers without a broker-channel descriptor accepted")
	}
	wrongFD := withBrokers
	wrongFD.Descriptors = map[string]int{"packet-socket": 3, "network-lifecycle": 4, "broker-channel": 6}
	if read(wrongFD) == nil {
		t.Fatal("broker-channel on FD 6 accepted")
	}
	extra := validActivation()
	extra.Descriptors = map[string]int{"packet-socket": 3, "network-lifecycle": 4, "broker-channel": 5}
	if read(extra) == nil {
		t.Fatal("broker-channel without brokers accepted")
	}
	// Existing activations encode without a brokers field.
	raw, _ := json.Marshal(validActivation())
	if bytes.Contains(raw, []byte("brokers")) {
		t.Fatal("empty brokers serialized")
	}
}
