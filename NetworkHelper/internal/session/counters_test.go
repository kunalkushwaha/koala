package session

import (
	"context"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// countersSession is a session with only what counters need: a stack whose
// NIC 1 is a channel endpoint the test injects frames into.
func countersSession(t *testing.T, every time.Duration) (*Session, *channel.Endpoint, *eventLog) {
	t.Helper()
	st := stack.New(stack.Options{NetworkProtocols: []stack.NetworkProtocolFactory{ipv4.NewProtocol}})
	link := channel.New(16, 1500, "")
	if err := st.CreateNIC(1, link); err != nil {
		t.Fatal(err)
	}
	events := &eventLog{}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(func() { cancel(); st.Close() })
	s := &Session{stack: st, events: &eventSink{w: events}, ctx: ctx, cancel: cancel, countersEvery: every}
	s.readySent.Store(true)
	return s, link, events
}

// guestSends puts one frame of size bytes from the guest onto the NIC.
func guestSends(link *channel.Endpoint, size int) {
	link.InjectInbound(header.IPv4ProtocolNumber, stack.NewPacketBuffer(stack.PacketBufferOptions{
		Payload: buffer.MakeWithData(make([]byte, size))}))
}

func number(t *testing.T, event map[string]any, key string) uint64 {
	t.Helper()
	value, ok := event[key].(float64)
	if !ok {
		t.Fatalf("%s missing in %v", key, event)
	}
	return uint64(value)
}

// W17C AC3: no traffic, no event; a change gives one event with the totals.
func TestCountersAreReportedOnlyWhenTheyChange(t *testing.T) {
	s, link, events := countersSession(t, 0)
	s.reportCounters(false)
	if got := len(events.kinds("counters")); got != 0 {
		t.Fatalf("idle session reported counters %d times", got)
	}
	guestSends(link, 300)
	guestSends(link, 200)
	s.reportCounters(false)
	s.reportCounters(false)
	reports := events.kinds("counters")
	if len(reports) != 1 {
		t.Fatalf("want one report for one change, got %d: %s", len(reports), events.String())
	}
	if sent := number(t, reports[0], "guestSentBytes"); sent != 500 {
		t.Fatalf("guestSentBytes = %d, want 500", sent)
	}
	if packets := number(t, reports[0], "guestSentPackets"); packets != 2 {
		t.Fatalf("guestSentPackets = %d, want 2", packets)
	}
	if received := number(t, reports[0], "guestReceivedBytes"); received != 0 {
		t.Fatalf("guestReceivedBytes = %d, want 0", received)
	}
}

// After cancellation only the final report (just before closed) is made,
// even with nothing new to report, so the manager always has the totals.
func TestCountersFinalReportFollowsCancellation(t *testing.T) {
	s, link, events := countersSession(t, 0)
	guestSends(link, 100)
	s.reportCounters(false)
	s.cancel()
	guestSends(link, 50)
	s.reportCounters(false)
	if got := len(events.kinds("counters")); got != 1 {
		t.Fatalf("a cancelled session reported periodically: %s", events.String())
	}
	s.reportCounters(true)
	reports := events.kinds("counters")
	if len(reports) != 2 || number(t, reports[1], "guestSentBytes") != 150 {
		t.Fatalf("want a final report of 150 bytes: %s", events.String())
	}
}

func TestCountersAreReportedPeriodicallyWhileTheyChange(t *testing.T) {
	s, link, events := countersSession(t, 20*time.Millisecond)
	done := make(chan struct{})
	go func() { s.reportCountersPeriodically(); close(done) }()
	guestSends(link, 64)
	deadline := time.Now().Add(generous)
	for len(events.kinds("counters")) == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if len(events.kinds("counters")) != 1 {
		t.Fatalf("no periodic report after a change: %s", events.String())
	}
	time.Sleep(100 * time.Millisecond)
	if got := len(events.kinds("counters")); got != 1 {
		t.Fatalf("an idle session kept reporting: %d reports", got)
	}
	s.cancel()
	select {
	case <-done:
	case <-time.After(generous):
		t.Fatal("the reporter did not stop with the session")
	}
}

// A session that never sent ready (it failed to start) reports no counters,
// not even the final one: its first and only event stays closed.
func TestCountersAreNotReportedBeforeReady(t *testing.T) {
	s, link, events := countersSession(t, 0)
	s.readySent.Store(false)
	guestSends(link, 100)
	s.reportCounters(false)
	s.cancel()
	s.reportCounters(true)
	if got := len(events.kinds("counters")); got != 0 {
		t.Fatalf("counters before ready: %s", events.String())
	}
}
