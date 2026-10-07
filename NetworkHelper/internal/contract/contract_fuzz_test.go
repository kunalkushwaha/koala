package contract

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
)

// S02A1: the activation decoder never panics, and an accepted activation is
// bound to the inherited descriptors and its own policy digest.
func FuzzReadActivation(f *testing.F) {
	valid, _ := json.Marshal(validActivation())
	f.Add(valid)
	if fixture, err := os.ReadFile("../../../docs/contracts/fixtures/network/valid/activation.json"); err == nil {
		f.Add(fixture)
	}
	f.Add([]byte(`{}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		activation, compiled, err := ReadActivation(bytes.NewReader(data))
		if err != nil {
			return
		}
		if activation.Descriptors["packet-socket"] != 3 || activation.Descriptors["network-lifecycle"] != 4 ||
			compiled == nil || compiled.Digest() != activation.PolicyDigest {
			t.Fatalf("accepted an unbound activation: %s", data)
		}
	})
}
