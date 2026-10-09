package session

import (
	"encoding/json"
	"errors"
	"net"
	"os"
	"sync"
	"syscall"
	"time"
)

// BrokerAckTimeout bounds the wait for koala-broker to acknowledge a passed
// connection (B01A2).
var BrokerAckTimeout = 5 * time.Second

var errBrokerUnavailable = errors.New("broker channel unavailable")

// brokerChannel is the inherited datagram channel to koala-broker. For each
// guest connection it passes one end of a fresh stream socketpair with
// {"grant":NAME,"id":n}, and keeps that end open until {"ack":n} arrives: on
// macOS a passed socket whose only reference is in flight can be flushed by
// the kernel's in-flight descriptor collector (found in B01A1).
type brokerChannel struct {
	conn    *net.UnixConn
	mu      sync.Mutex
	nextID  uint64
	waiting map[uint64]chan struct{}
	closed  bool
}

func newBrokerChannel(conn *net.UnixConn) *brokerChannel {
	channel := &brokerChannel{conn: conn, waiting: map[uint64]chan struct{}{}}
	go channel.readAcks()
	return channel
}

func (b *brokerChannel) readAcks() {
	buffer := make([]byte, 256)
	control := make([]byte, syscall.CmsgSpace(4*4))
	for {
		n, oobn, _, _, err := b.conn.ReadMsgUnix(buffer, control)
		if err != nil {
			b.fail()
			return
		}
		// The broker never sends descriptors; close any that arrive.
		if oobn > 0 {
			if messages, parseErr := syscall.ParseSocketControlMessage(control[:oobn]); parseErr == nil {
				for _, message := range messages {
					if fds, rightsErr := syscall.ParseUnixRights(&message); rightsErr == nil {
						for _, fd := range fds {
							_ = syscall.Close(fd)
						}
					}
				}
			}
		}
		var ack struct {
			Ack *uint64 `json:"ack"`
		}
		if json.Unmarshal(buffer[:n], &ack) != nil || ack.Ack == nil {
			continue
		}
		b.mu.Lock()
		done, ok := b.waiting[*ack.Ack]
		delete(b.waiting, *ack.Ack)
		b.mu.Unlock()
		if ok {
			close(done)
		}
	}
}

// fail marks the channel gone and releases every waiter.
func (b *brokerChannel) fail() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return
	}
	b.closed = true
	for id, done := range b.waiting {
		close(done)
		delete(b.waiting, id)
	}
}

func (b *brokerChannel) isClosed() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.closed
}

// Connect hands one new connection for grant to the broker and returns the
// local end, once the broker has acknowledged it.
func (b *brokerChannel) Connect(grant string) (net.Conn, error) {
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, err
	}
	syscall.CloseOnExec(pair[0])
	syscall.CloseOnExec(pair[1])
	release := func() { _ = syscall.Close(pair[0]); _ = syscall.Close(pair[1]) }

	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		release()
		return nil, errBrokerUnavailable
	}
	b.nextID++
	id := b.nextID
	done := make(chan struct{})
	b.waiting[id] = done
	b.mu.Unlock()

	message, _ := json.Marshal(map[string]any{"grant": grant, "id": id})
	// The manager keeps the broker end of this channel, so it survives a
	// broker restart (B01A2b): while the broker is down, datagrams queue, and
	// a full queue is a timeout for this connection, not a lost channel.
	_ = b.conn.SetWriteDeadline(time.Now().Add(BrokerAckTimeout))
	if _, _, err := b.conn.WriteMsgUnix(message, syscall.UnixRights(pair[1]), nil); err != nil {
		b.forget(id)
		release()
		if netErr, ok := err.(net.Error); !ok || !netErr.Timeout() {
			b.fail()
		}
		return nil, errBrokerUnavailable
	}
	timer := time.NewTimer(BrokerAckTimeout)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
		b.forget(id)
		release()
		return nil, errBrokerUnavailable
	}
	if b.isClosed() {
		release()
		return nil, errBrokerUnavailable
	}
	// Acknowledged: the broker holds its own reference now.
	_ = syscall.Close(pair[1])
	file := os.NewFile(uintptr(pair[0]), "koala-broker-connection")
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		return nil, err
	}
	return conn, nil
}

func (b *brokerChannel) forget(id uint64) {
	b.mu.Lock()
	delete(b.waiting, id)
	b.mu.Unlock()
}

func (b *brokerChannel) Close() error {
	b.fail()
	return b.conn.Close()
}
