package session

import (
	"io"
	"net"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
)

// S01D: the first datagrams of a UDP flow arrive together (QUIC opens with
// several), and gVisor's forwarder offers each one until the flow's endpoint
// exists. Each flow is set up once: no other setup reaches CreateEndpoint,
// whose failure path deadlocks in this gVisor version while holding a
// pending-dial slot. When the flow ends, its tuple is free again.
func TestUDPBurstSetsEachFlowUpOnceAndFreesEverySlot(t *testing.T) {
	compiled, err := policy.Compile(policy.Policy{
		SchemaVersion: policy.SchemaVersion, VMID: "vm", RunID: "run", SpecGeneration: 1, RouteRevision: 1,
		Internet: false, GuestAddress: "192.168.127.2", GuestMAC: "5a:94:ef:e4:0c:ee",
		GatewayAddress: "192.168.127.1", GatewayMAC: "5a:94:ef:e4:0c:dd", MaxActiveFlows: 64, MaxDNSAnswers: 4,
		Grants: []policy.Grant{{Kind: "host-service", Protocol: policy.UDP, Address: "203.0.113.9", Port: 443}},
	})
	if err != nil {
		t.Fatal(err)
	}
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	helperConn, err := net.FileConn(os.NewFile(uintptr(pair[0]), "helper"))
	if err != nil {
		t.Fatal(err)
	}
	guestConn, err := net.FileConn(os.NewFile(uintptr(pair[1]), "guest"))
	if err != nil {
		t.Fatal(err)
	}
	defer guestConn.Close()
	dialer := &recordingDialer{}
	session, err := New(compiled, helperConn, io.Discard, dialer)
	if err != nil {
		t.Fatal(err)
	}
	control, closeControl := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- session.Run(control) }()
	defer func() { _ = closeControl.Close(); <-done; endStack(session) }()

	burst := func(round byte) {
		for flow := uint16(0); flow < 4; flow++ { // four flows, eight datagrams each, back to back
			for i := byte(0); i < 8; i++ {
				if _, err := guestConn.Write(udpFrame("203.0.113.9", 41000+flow, 443, []byte{round, i})); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	settled := func(dials int) int { // the slots still held once the flows are dialed and setups have had time
		for deadline := time.Now().Add(generous); len(dialer.seen()) < dials && time.Now().Before(deadline); {
			time.Sleep(20 * time.Millisecond)
		}
		for deadline := time.Now().Add(generous); len(session.pending) > 0 && time.Now().Before(deadline); {
			time.Sleep(20 * time.Millisecond)
		}
		return len(session.pending)
	}

	burst(1)
	if held := settled(4); held != 0 {
		t.Fatalf("%d pending-dial slots are still held after the burst (setups deadlocked)", held)
	}
	if dials := dialer.seen(); len(dials) != 4 {
		t.Fatalf("each flow must be dialed once: %v", dials)
	}

	// The flows end after 10 s without datagrams; their tuples are free again.
	// S01E: wait for that, not for a fixed time.
	live := func() int {
		session.udpMu.Lock()
		defer session.udpMu.Unlock()
		return len(session.udpTuples)
	}
	for deadline := time.Now().Add(30 * time.Second); live() > 0 && time.Now().Before(deadline); {
		time.Sleep(100 * time.Millisecond)
	}
	if n := live(); n != 0 {
		t.Fatalf("%d UDP tuples still claimed after the flows went idle", n)
	}
	burst(2)
	if held := settled(8); held != 0 {
		t.Fatalf("%d pending-dial slots are still held after the second burst", held)
	}
	if dials := dialer.seen(); len(dials) != 8 {
		t.Fatalf("each ended flow must be set up again, once: %v", dials)
	}
}
