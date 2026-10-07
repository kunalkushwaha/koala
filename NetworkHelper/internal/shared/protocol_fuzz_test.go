package shared

import "testing"

// S02A1: the shared-helper manifest and control decoders never panic, and an
// accepted manifest has exactly the expected number of distinct sessions.
func FuzzParseManifest(f *testing.F) {
	f.Add(manifestJSON([]ManifestItem{{SessionID: "run-a", PacketFD: 10, Policy: testPolicy("run-a")}}), uint8(1))
	f.Add(manifestJSON([]ManifestItem{{SessionID: "run-a", PacketFD: 10, Policy: testPolicy("run-a")},
		{SessionID: "run-b", PacketFD: 11, Policy: testPolicy("run-b")}}), uint8(2))
	f.Add([]byte(`{"schemaVersion":1,"sessions":[]}`), uint8(0))
	f.Fuzz(func(t *testing.T, data []byte, count uint8) {
		items, err := ParseManifest(data, int(count))
		if err != nil {
			return
		}
		if len(items) != int(count) {
			t.Fatalf("accepted %d sessions, expected %d", len(items), count)
		}
	})
}

func FuzzParseControl(f *testing.F) {
	for _, seed := range []string{`{"schemaVersion":1,"sessionID":"run-a","command":"close"}`,
		`{"schemaVersion":1,"sessionID":"run-a","command":"suspend","routeRevision":2}`,
		`{"schemaVersion":1,"sessionID":"run-b","command":"close"}`, `{}`} {
		f.Add([]byte(seed))
	}
	known := map[string]struct{}{"run-a": {}}
	f.Fuzz(func(t *testing.T, data []byte) {
		control, err := ParseControl(data, known)
		if err != nil {
			return
		}
		if _, ok := known[control.SessionID]; !ok {
			t.Fatalf("accepted control for unknown session %q", control.SessionID)
		}
	})
}
