package shared

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

const SchemaVersion = 1

type Manifest struct {
	SchemaVersion int            `json:"schemaVersion"`
	Sessions      []ManifestItem `json:"sessions"`
}

type ManifestItem struct {
	SessionID string        `json:"sessionID"`
	PacketFD  int           `json:"packetFD"`
	Policy    policy.Policy `json:"policy"`
}

type CompiledItem struct {
	SessionID string
	PacketFD  int
	Policy    *policy.Compiled
}

type Control struct {
	SchemaVersion      int      `json:"schemaVersion"`
	SessionID          string   `json:"sessionID"`
	Command            string   `json:"command"`
	RouteRevision      uint64   `json:"routeRevision,omitempty"`
	PolicyDigest       string   `json:"policyDigest,omitempty"`
	ProhibitedPrefixes []string `json:"prohibitedPrefixes,omitempty"`
}

func ParseManifest(data []byte, expectedCount int) ([]CompiledItem, error) {
	var manifest Manifest
	if err := decodeStrict(data, &manifest); err != nil {
		return nil, fmt.Errorf("decode manifest: %w", err)
	}
	if manifest.SchemaVersion != SchemaVersion {
		return nil, fmt.Errorf("unsupported manifest schemaVersion %d", manifest.SchemaVersion)
	}
	if len(manifest.Sessions) == 0 || len(manifest.Sessions) != expectedCount {
		return nil, fmt.Errorf("manifest contains %d sessions, expected %d", len(manifest.Sessions), expectedCount)
	}
	ids := make(map[string]struct{}, len(manifest.Sessions))
	fds := make(map[int]struct{}, len(manifest.Sessions))
	result := make([]CompiledItem, 0, len(manifest.Sessions))
	for _, item := range manifest.Sessions {
		if item.SessionID == "" || item.SessionID != item.Policy.RunID {
			return nil, fmt.Errorf("sessionID must equal the nonempty policy runID")
		}
		if item.PacketFD < 3 {
			return nil, fmt.Errorf("packet descriptor %d must be >= 3", item.PacketFD)
		}
		if _, exists := ids[item.SessionID]; exists {
			return nil, fmt.Errorf("duplicate sessionID %q", item.SessionID)
		}
		if _, exists := fds[item.PacketFD]; exists {
			return nil, fmt.Errorf("duplicate packet descriptor %d", item.PacketFD)
		}
		compiled, err := policy.Compile(item.Policy)
		if err != nil {
			return nil, fmt.Errorf("session %q policy: %w", item.SessionID, err)
		}
		ids[item.SessionID] = struct{}{}
		fds[item.PacketFD] = struct{}{}
		result = append(result, CompiledItem{SessionID: item.SessionID, PacketFD: item.PacketFD, Policy: compiled})
	}
	return result, nil
}

func ParseControl(data []byte, known map[string]struct{}) (Control, error) {
	var control Control
	if err := decodeStrict(data, &control); err != nil {
		return Control{}, fmt.Errorf("decode control: %w", err)
	}
	if control.SchemaVersion != SchemaVersion {
		return Control{}, fmt.Errorf("unsupported control schemaVersion %d", control.SchemaVersion)
	}
	if _, exists := known[control.SessionID]; !exists {
		return Control{}, fmt.Errorf("unknown sessionID %q", control.SessionID)
	}
	switch control.Command {
	case "suspend", "resume", "close":
	default:
		return Control{}, fmt.Errorf("unsupported control command %q", control.Command)
	}
	return control, nil
}

func EncodeSessionControl(control Control) ([]byte, error) {
	value := map[string]any{
		"command":            control.Command,
		"routeRevision":      control.RouteRevision,
		"policyDigest":       control.PolicyDigest,
		"prohibitedPrefixes": control.ProhibitedPrefixes,
	}
	data, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	return append(data, '\n'), nil
}

func decodeStrict(data []byte, destination any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(destination); err != nil {
		return err
	}
	var trailing any
	if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
		if err == nil {
			return errors.New("trailing value")
		}
		return err
	}
	return nil
}

type EventMux struct {
	mu sync.Mutex
	w  io.Writer
}

func NewEventMux(writer io.Writer) *EventMux { return &EventMux{w: writer} }

func (m *EventMux) Writer(sessionID string) io.Writer {
	return taggedWriter{mux: m, sessionID: sessionID}
}

type taggedWriter struct {
	mux       *EventMux
	sessionID string
}

func (w taggedWriter) Write(data []byte) (int, error) {
	var event map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(data), &event); err != nil {
		return 0, fmt.Errorf("tag helper event: %w", err)
	}
	event["sessionID"] = w.sessionID
	encoded, err := json.Marshal(event)
	if err != nil {
		return 0, err
	}
	encoded = append(encoded, '\n')
	w.mux.mu.Lock()
	defer w.mux.mu.Unlock()
	if _, err := w.mux.w.Write(encoded); err != nil {
		return 0, err
	}
	return len(data), nil
}
