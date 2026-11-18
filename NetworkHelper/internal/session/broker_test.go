package session

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"runtime"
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

// readerBlocked returns once the channel's reader has handled a datagram and
// gone back to its read: the broker acks a waiter the test registers, and the
// reader releases it.
func readerBlocked(t *testing.T, channel *brokerChannel, broker *net.UnixConn) {
	t.Helper()
	done := make(chan struct{})
	channel.mu.Lock()
	channel.waiting[1000] = done
	channel.mu.Unlock()
	if _, err := broker.Write([]byte(`{"ack":1000}`)); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(generous):
		t.Fatal("the reader never handled the broker's ack")
	}
	// The reader loops straight back to its read; give it a moment to block.
	time.Sleep(50 * time.Millisecond)
}

// #491: the broker's end closes while the channel's reader is blocked in its
// read, the case that used to fail now and then. A Linux sequenced-packet
// pair wakes that read with EOF, so the channel notices at once. A Darwin
// datagram pair never wakes a blocked read (the kernel sends no event for the
// peer's close), so there the next Connect's send finds the loss
// ("connection reset by peer") and refuses at once. Either way a lost channel
// refuses quickly, and stays closed.
func TestBrokerChannelLossRefusesAtOnce(t *testing.T) {
	helper, broker := channelPair(t)
	channel := newBrokerChannel(helper)
	defer channel.Close()
	readerBlocked(t, channel, broker)
	_ = broker.Close()
	if runtime.GOOS == "linux" {
		// S01E: wait until the channel has seen the loss, however slow the run.
		for deadline := time.Now().Add(generous); !channel.isClosed() && time.Now().Before(deadline); {
			time.Sleep(10 * time.Millisecond)
		}
		if !channel.isClosed() {
			t.Fatal("the channel never noticed the broker's end closing")
		}
	}
	for attempt := 1; attempt <= 2; attempt++ {
		started := time.Now()
		if _, err := channel.Connect("openai"); err != errBrokerUnavailable {
			t.Fatalf("attempt %d: expected unavailable, got %v", attempt, err)
		}
		if time.Since(started) > time.Second {
			t.Fatalf("attempt %d: a lost channel should refuse quickly, took %v", attempt, time.Since(started))
		}
		if !channel.isClosed() {
			t.Fatalf("attempt %d: the refusal left the channel open", attempt)
		}
	}
}

// #491: the same loss before the reader's first read: either platform's read
// fails at once (Darwin: "connection reset by peer"), and the channel notices.
func TestBrokerChannelLossBeforeTheFirstReadIsNoticed(t *testing.T) {
	helper, broker := channelPair(t)
	_ = broker.Close()
	channel := newBrokerChannel(helper)
	defer channel.Close()
	for deadline := time.Now().Add(generous); !channel.isClosed() && time.Now().Before(deadline); {
		time.Sleep(10 * time.Millisecond)
	}
	if !channel.isClosed() {
		t.Fatal("the channel never noticed the broker's end closing")
	}
	if _, err := channel.Connect("openai"); err != errBrokerUnavailable {
		t.Fatalf("expected unavailable, got %v", err)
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
