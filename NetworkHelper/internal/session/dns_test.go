package session

import (
	"bytes"
	"net"
	"strings"
	"testing"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	mdns "github.com/miekg/dns"
)

type dnsCaptureWriter struct {
	message *mdns.Msg
}

func (w *dnsCaptureWriter) LocalAddr() net.Addr       { return &net.UDPAddr{} }
func (w *dnsCaptureWriter) RemoteAddr() net.Addr      { return &net.UDPAddr{} }
func (w *dnsCaptureWriter) Write([]byte) (int, error) { return 0, nil }
func (w *dnsCaptureWriter) Close() error              { return nil }
func (w *dnsCaptureWriter) TsigStatus() error         { return nil }
func (w *dnsCaptureWriter) TsigTimersOnly(bool)       {}
func (w *dnsCaptureWriter) Hijack()                   {}
func (w *dnsCaptureWriter) WriteMsg(message *mdns.Msg) error {
	w.message = message.Copy()
	return nil
}

func TestIPv4InternetPolicyReturnsEmptySuccessForAAAA(t *testing.T) {
	var events bytes.Buffer
	s := &Session{
		policy: &policy.Compiled{Policy: policy.Policy{Internet: true}},
		events: &eventSink{w: &events},
	}
	request := new(mdns.Msg)
	request.SetQuestion("example.com.", mdns.TypeAAAA)
	writer := &dnsCaptureWriter{}

	s.handleDNS(writer, request)

	if writer.message == nil {
		t.Fatal("DNS handler did not write a response")
	}
	if writer.message.Rcode != mdns.RcodeSuccess || len(writer.message.Answer) != 0 {
		t.Fatalf("AAAA response = rcode %d with %d answers, want empty success",
			writer.message.Rcode, len(writer.message.Answer))
	}
	if !writer.message.RecursionAvailable {
		t.Fatal("internet-enabled response did not advertise recursion")
	}
	if !strings.Contains(events.String(), `"reason":"ipv6-unavailable"`) {
		t.Fatalf("missing IPv4-only decision event: %s", events.String())
	}
}

func TestDisabledInternetRefusesAAAA(t *testing.T) {
	s := &Session{
		policy: &policy.Compiled{Policy: policy.Policy{Internet: false}},
		events: &eventSink{},
	}
	request := new(mdns.Msg)
	request.SetQuestion("example.com.", mdns.TypeAAAA)
	writer := &dnsCaptureWriter{}

	s.handleDNS(writer, request)

	if writer.message == nil || writer.message.Rcode != mdns.RcodeRefused {
		t.Fatalf("AAAA response = %#v, want refused", writer.message)
	}
}
