package contract

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"sync"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

type Endpoint struct {
	IPv4 string `json:"ipv4"`
	MAC  string `json:"mac"`
}

type Grant struct {
	Kind     string          `json:"kind"`
	Protocol policy.Protocol `json:"protocol"`
	Address  string          `json:"address,omitempty"`
	CIDR     string          `json:"cidr,omitempty"`
	Port     uint16          `json:"port"`
}

type DNS struct {
	MaxAnswers           int `json:"maxAnswers"`
	QueryTimeoutMillis   int `json:"queryTimeoutMilliseconds"`
	MaxConcurrentLookups int `json:"maxConcurrentLookups"`
}

type Alias struct {
	Name         string `json:"name"`
	GuestAddress string `json:"guestAddress"`
	FinalAddress string `json:"finalAddress"`
}

// Publish is one requested inbound listener (S01B1). HostPort 0 asks the
// kernel for a port; the ready event reports the actual one.
type Publish struct {
	Protocol    policy.Protocol `json:"protocol"`
	Scope       string          `json:"scope"`
	HostAddress string          `json:"hostAddress"`
	HostPort    uint16          `json:"hostPort"`
	GuestPort   uint16          `json:"guestPort"`
}

// Broker is one broker grant (B01A2): its alias name and guest address.
type Broker struct {
	Name         string `json:"name"`
	GuestAddress string `json:"guestAddress"`
}

// BrokerChannelFD is the inherited channel to koala-broker, of type
// BrokerChannelSocketType, present exactly when the activation has brokers.
const BrokerChannelFD = 5

type Quotas struct {
	MaxFlows        int `json:"maxFlows"`
	MaxPendingDials int `json:"maxPendingDials"`
}

type Activation struct {
	SchemaVersion       int       `json:"schemaVersion"`
	PolicySchemaVersion int       `json:"policySchemaVersion"`
	VMID                string    `json:"vmId"`
	RunID               string    `json:"runId"`
	SpecGeneration      uint64    `json:"specGeneration"`
	RouteRevision       uint64    `json:"routeRevision"`
	PolicyDigest        string    `json:"policyDigest"`
	Internet            bool      `json:"internet"`
	Guest               Endpoint  `json:"guest"`
	Gateway             Endpoint  `json:"gateway"`
	ProhibitedPrefixes  []string  `json:"prohibitedPrefixes"`
	ProtectedPrefixes   []string  `json:"protectedPrefixes"`
	HostPrefixes        []string  `json:"hostPrefixes"`
	Grants              []Grant   `json:"grants"`
	DNS                 DNS       `json:"dns"`
	Aliases             []Alias   `json:"aliases"`
	Quotas              Quotas    `json:"quotas"`
	Publish             []Publish `json:"publish,omitempty"`
	Brokers             []Broker  `json:"brokers,omitempty"`
	// Domains are W19A domain grants (internet off only); omitted when none.
	Domains     []policy.Domain `json:"domains,omitempty"`
	Descriptors map[string]int  `json:"descriptors"`
}

var identity = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$`)
var digest = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)

func ReadActivation(reader io.Reader) (Activation, *policy.Compiled, error) {
	var activation Activation
	decoder := json.NewDecoder(io.LimitReader(reader, (1<<20)+1))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&activation); err != nil {
		return activation, nil, fmt.Errorf("decode activation: %w", err)
	}
	if activation.SchemaVersion != 2 || activation.PolicySchemaVersion != 2 {
		return activation, nil, errors.New("unsupported activation schema")
	}
	if !identity.MatchString(activation.VMID) || !identity.MatchString(activation.RunID) ||
		activation.SpecGeneration == 0 || activation.RouteRevision == 0 ||
		!digest.MatchString(activation.PolicyDigest) {
		return activation, nil, errors.New("invalid activation identity")
	}
	roles := 2
	if len(activation.Brokers) > 0 {
		roles = 3
		if activation.Descriptors["broker-channel"] != BrokerChannelFD {
			return activation, nil, errors.New("activation descriptor roles do not match inherited descriptors")
		}
	}
	if len(activation.Descriptors) != roles || activation.Descriptors["packet-socket"] != 3 ||
		activation.Descriptors["network-lifecycle"] != 4 {
		return activation, nil, errors.New("activation descriptor roles do not match inherited descriptors")
	}
	if len(activation.Grants) > 8192 || activation.Quotas.MaxFlows < 1 ||
		activation.Quotas.MaxFlows > 4096 || activation.Quotas.MaxPendingDials < 1 ||
		activation.Quotas.MaxPendingDials > 256 {
		return activation, nil, errors.New("activation quota exceeded")
	}
	if net.ParseIP(activation.Guest.IPv4).To4() == nil ||
		net.ParseIP(activation.Gateway.IPv4).To4() == nil {
		return activation, nil, errors.New("activation requires IPv4 endpoints")
	}
	grants := make([]policy.Grant, 0, len(activation.Grants))
	for _, grant := range activation.Grants {
		grants = append(grants, policy.Grant{Kind: grant.Kind, Protocol: grant.Protocol,
			Address: grant.Address, CIDR: grant.CIDR, Port: grant.Port})
	}
	aliases := make([]policy.Alias, 0, len(activation.Aliases))
	for _, alias := range activation.Aliases {
		aliases = append(aliases, policy.Alias{Name: alias.Name,
			GuestAddress: alias.GuestAddress, FinalAddress: alias.FinalAddress})
	}
	if len(activation.Publish) > 64 {
		return activation, nil, errors.New("activation quota exceeded")
	}
	publish := make([]policy.Publish, 0, len(activation.Publish))
	for _, entry := range activation.Publish {
		publish = append(publish, policy.Publish{Protocol: entry.Protocol, Scope: entry.Scope,
			HostAddress: entry.HostAddress, HostPort: entry.HostPort, GuestPort: entry.GuestPort})
	}
	brokers := make([]policy.Broker, 0, len(activation.Brokers))
	for _, broker := range activation.Brokers {
		brokers = append(brokers, policy.Broker{Name: broker.Name, GuestAddress: broker.GuestAddress})
	}
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: activation.VMID, RunID: activation.RunID,
		SpecGeneration: activation.SpecGeneration, RouteRevision: activation.RouteRevision,
		Internet: activation.Internet, GuestAddress: activation.Guest.IPv4, GuestMAC: activation.Guest.MAC,
		GatewayAddress: activation.Gateway.IPv4, GatewayMAC: activation.Gateway.MAC,
		ProhibitedPrefixes: activation.ProhibitedPrefixes, ProtectedPrefixes: activation.ProtectedPrefixes,
		HostPrefixes: activation.HostPrefixes, Grants: grants, Aliases: aliases, Publish: publish, Brokers: brokers,
		Domains:         activation.Domains,
		MaxActiveFlows:  activation.Quotas.MaxFlows,
		MaxPendingDials: activation.Quotas.MaxPendingDials, MaxDNSAnswers: activation.DNS.MaxAnswers,
		DNSTimeoutMillis: activation.DNS.QueryTimeoutMillis, MaxDNSLookups: activation.DNS.MaxConcurrentLookups,
	})
	if err == nil {
		compiled.UseControlDigest(activation.PolicyDigest)
	}
	return activation, compiled, err
}

type EventWriter struct {
	mu       sync.Mutex
	w        io.Writer
	runID    string
	revision uint64
	sequence uint64
}

func NewEventWriter(writer io.Writer, runID string, revision uint64) *EventWriter {
	return &EventWriter{w: writer, runID: runID, revision: revision}
}

func (w *EventWriter) Write(data []byte) (int, error) {
	var source map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(data), &source); err != nil {
		return 0, err
	}
	kind, _ := source["kind"].(string)
	if (kind == "dial-decision" || kind == "dns-decision") && source["allowed"] == true {
		return len(data), nil
	}
	allowed := map[string]bool{"ready": true, "flow-open": true, "flow-close": true,
		"frame-denied": true, "suspended": true, "resumed": true, "closed": true, "counters": true}
	if !allowed[kind] {
		source["originalKind"] = kind
		kind = "frame-denied"
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	// Only the acknowledgement advances the envelope revision (S01C3). A
	// decision taken after Resume switched revisions but written before
	// "resumed" would otherwise reach the manager carrying a revision it has
	// not acknowledged, and fail the session.
	if value, ok := source["routeRevision"].(float64); ok && kind == "resumed" && uint64(value) >= w.revision {
		w.revision = uint64(value)
	}
	for _, key := range []string{"kind", "at", "vmID", "runID", "routeRevision"} {
		delete(source, key)
	}
	w.sequence++
	event := map[string]any{"schemaVersion": 1, "runId": w.runID,
		"sequence": w.sequence, "kind": kind, "routeRevision": w.revision}
	if len(source) > 0 {
		event["detail"] = source
	}
	encoded, err := json.Marshal(event)
	if err != nil {
		return 0, err
	}
	encoded = append(encoded, '\n')
	if _, err := w.w.Write(encoded); err != nil {
		return 0, err
	}
	return len(data), nil
}
