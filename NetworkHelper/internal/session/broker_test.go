package session

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/koala-vm/koala/networkhelper/internal/contract"
)

// fakeBroker is the koala-broker end of the channel: it receives one
// datagram with a passed socket and optionally acknowledges it.
func channelPair(t *testing.T) (*net.UnixConn, *net.UnixConn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, contract.BrokerChannelSocketType, 0)
	if err != nil {
		t.Fatal(err)
	}
	conn := func(fd int) *net.UnixConn {
		file := os.NewFile(uintptr(fd), "channel")
		c, err := net.FileConn(file)
		_ = file.Close()
		if err != nil {
			t.Fatal(err)
		}
		return c.(*net.UnixConn)
	}
	return conn(fds[0]), conn(fds[1])
}

func receive(t *testing.T, broker *net.UnixConn) (map[string]any, net.Conn) {
	t.Helper()
	buffer, control := make([]byte, 256), make([]byte, syscall.CmsgSpace(4))
	n, oobn, _, _, err := broker.ReadMsgUnix(buffer, control)
	if err != nil {
		t.Fatal(err)
	}
	var message map[string]any
	if err := json.Unmarshal(buffer[:n], &message); err != nil {
		t.Fatal(err)
	}
	messages, _ := syscall.ParseSocketControlMessage(control[:oobn])
	fds, _ := syscall.ParseUnixRights(&messages[0])
	file := os.NewFile(uintptr(fds[0]), "passed")
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		t.Fatal(err)
	}
	return message, conn
}

func TestBrokerConnectWaitsForAckThenRelays(t *testing.T) {
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	result := make(chan net.Conn, 1)
	go func() {
		conn, err := channel.Connect("openai")
		if err != nil {
			t.Error(err)
		}
		result <- conn
	}()
	message, passed := receive(t, broker)
	if message["grant"] != "openai" || message["id"] != float64(1) || len(message) != 2 {
		t.Fatalf("channel message: %#v", message)
	}
	select {
	case <-result:
		t.Fatal("Connect returned before the ack")
	case <-time.After(200 * time.Millisecond):
	}
	_, _ = broker.Write([]byte(`{"ack":1}`))
	local := <-result
	if local == nil {
		t.Fatal("no connection")
	}
	_, _ = local.Write([]byte("guest-bytes"))
	buffer := make([]byte, 32)
	n, _ := passed.Read(buffer)
	if string(buffer[:n]) != "guest-bytes" {
		t.Fatalf("broker read %q", buffer[:n])
	}
	_, _ = passed.Write([]byte("broker-bytes"))
	n, _ = local.Read(buffer)
	if string(buffer[:n]) != "broker-bytes" {
		t.Fatalf("guest read %q", buffer[:n])
	}
	// The helper released its copy after the ack: closing the broker's end
	// is seen as EOF by the local end.
	_ = passed.Close()
	_ = local.SetReadDeadline(time.Now().Add(generous))
	if _, err := local.Read(buffer); err != io.EOF {
		t.Fatalf("expected EOF after the broker closed, got %v", err)
	}
}

func TestBrokerConnectTimesOutWithoutAck(t *testing.T) {
	previous := BrokerAckTimeout
	BrokerAckTimeout = 300 * time.Millisecond
	defer func() { BrokerAckTimeout = previous }()
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	started := time.Now()
	go func() { _, _ = receive(t, broker) }()
	if _, err := channel.Connect("openai"); err != errBrokerUnavailable {
		t.Fatalf("expected unavailable, got %v", err)
	}
	if elapsed := time.Since(started); elapsed < 250*time.Millisecond || elapsed > 2*time.Second {
		t.Fatalf("timeout took %v", elapsed)
	}
	// A late ack for the abandoned id is ignored.
	_, _ = broker.Write([]byte(`{"ack":1}`))
}

func TestBrokerChannelLossRefusesAtOnce(t *testing.T) {
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	_ = broker.Close()
	// S01E: wait until the channel has seen the loss, however slow the run.
	lost := func() bool { channel.mu.Lock(); defer channel.mu.Unlock(); return channel.closed }
	for deadline := time.Now().Add(generous); !lost() && time.Now().Before(deadline); {
		time.Sleep(10 * time.Millisecond)
	}
	if !lost() {
		t.Fatal("the channel never noticed the broker's end closing")
	}
	started := time.Now()
	if _, err := channel.Connect("openai"); err != errBrokerUnavailable {
		t.Fatalf("expected unavailable, got %v", err)
	}
	if time.Since(started) > time.Second {
		t.Fatal("a lost channel should refuse quickly")
	}
}

func TestBrokerChannelClosesStrayDescriptors(t *testing.T) {
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	pair, _ := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if _, _, err := broker.WriteMsgUnix([]byte(`{"ack":99}`), syscall.UnixRights(pair[0]), nil); err != nil {
		t.Fatal(err)
	}
	_ = syscall.Close(pair[0])
	// The helper closes the stray descriptor, so its peer sees EOF.
	_ = syscall.SetsockoptTimeval(pair[1], syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &syscall.Timeval{Sec: 2})
	buffer := make([]byte, 4)
	n, err := syscall.Read(pair[1], buffer)
	if n != 0 || err != nil {
		t.Fatalf("stray descriptor not closed: n=%d err=%v", n, err)
	}
}

// B01A2b: the channel outlives a broker restart. With nobody reading, queued
// connections time out one by one without closing the channel; once a
// (new) broker reads and acks, connections work again.
func TestBrokerChannelSurvivesAnAbsentReader(t *testing.T) {
	previous := BrokerAckTimeout
	BrokerAckTimeout = 200 * time.Millisecond
	defer func() { BrokerAckTimeout = previous }()
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	for i := 0; i < 3; i++ {
		if _, err := channel.Connect("openai"); err != errBrokerUnavailable {
			t.Fatalf("expected a timeout while the broker is away, got %v", err)
		}
	}
	if channel.isClosed() {
		t.Fatal("timeouts closed the channel")
	}
	// The "restarted" broker drains the queue and acks the next connection.
	go func() {
		for {
			message, passed := receive(t, broker)
			_ = passed.Close()
			if message["id"] == float64(4) {
				_, _ = broker.Write([]byte(`{"ack":4}`))
				return
			}
		}
	}()
	BrokerAckTimeout = 2 * time.Second
	conn, err := channel.Connect("openai")
	if err != nil {
		t.Fatalf("after the broker returned: %v", err)
	}
	_ = conn.Close()
}
