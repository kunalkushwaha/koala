//go:build linux

package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// L07F1 AC5: koala-net --vhost-user.

func TestTheVhostUserDeviceRefusesToRunUnconfined(t *testing.T) {
	// This test process is not confined, and the real check runs before any
	// inherited descriptor is touched.
	err := runVhostUser()
	if err == nil || !strings.Contains(err.Error(), "not confined") {
		t.Fatalf("runVhostUser unconfined: %v", err)
	}
}

type vhostRig struct {
	t        *testing.T
	path     string
	frames   *net.UnixConn // the session's end
	control  int           // the worker's end (SOCK_SEQPACKET)
	finished chan error
}

func newVhostRig(t *testing.T) *vhostRig {
	t.Helper()
	path := filepath.Join(t.TempDir(), "net.sock")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	framesPair := socketpair(t, unix.SOCK_DGRAM)
	controlPair := socketpair(t, unix.SOCK_SEQPACKET)
	deviceFrames, err := fileUnixConn(framesPair[0], "frames")
	if err != nil {
		t.Fatal(err)
	}
	sessionFrames, err := fileUnixConn(framesPair[1], "session")
	if err != nil {
		t.Fatal(err)
	}
	deviceControl, err := fileUnixConn(controlPair[0], "control")
	if err != nil {
		t.Fatal(err)
	}
	r := &vhostRig{t: t, path: path, frames: sessionFrames, control: controlPair[1], finished: make(chan error, 1)}
	go func() { r.finished <- serveVhostUser(listener, deviceFrames, deviceControl) }()
	t.Cleanup(func() { _ = unix.Close(r.control); _ = r.frames.Close() })
	return r
}

func socketpair(t *testing.T, kind int) [2]int {
	t.Helper()
	pair, err := unix.Socketpair(unix.AF_UNIX, kind|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	return pair
}

// send writes one control message, with fds, and returns the answer.
func (r *vhostRig) send(message string, fds ...int) byte {
	r.t.Helper()
	var oob []byte
	if len(fds) > 0 {
		oob = unix.UnixRights(fds...)
	}
	if err := unix.Sendmsg(r.control, []byte(message), oob, nil, 0); err != nil {
		r.t.Fatal(err)
	}
	_ = unix.SetsockoptTimeval(r.control, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 5})
	answer := make([]byte, 4)
	n, err := unix.Read(r.control, answer)
	if err != nil || n != 1 {
		r.t.Fatalf("answer to %q: %d bytes, %v", message, n, err)
	}
	return answer[0]
}

func (r *vhostRig) wait() error {
	r.t.Helper()
	select {
	case err := <-r.finished:
		return err
	case <-time.After(5 * time.Second):
		r.t.Fatal("the device did not end")
		return nil
	}
}

func TestTheVhostUserControlReplacesOnlyWithADatagramSocket(t *testing.T) {
	r := newVhostRig(t)
	frontend, err := net.Dial("unix", r.path)
	if err != nil {
		t.Fatal(err)
	}
	dgram := socketpair(t, unix.SOCK_DGRAM)
	if got := r.send("R", dgram[0]); got != 'A' {
		t.Fatalf("a datagram socket: %q", got)
	}
	stream := socketpair(t, unix.SOCK_STREAM)
	if got := r.send("R", stream[0]); got != 'E' {
		t.Fatalf("a stream socket: %q", got)
	}
	if got := r.send("R"); got != 'E' {
		t.Fatalf("no descriptor: %q", got)
	}
	if got := r.send("X", dgram[1]); got != 'E' {
		t.Fatalf("an unknown message: %q", got)
	}
	file, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	if got := r.send("R", int(file.Fd())); got != 'E' {
		t.Fatalf("not a socket: %q", got)
	}
	_ = file.Close()
	// Only one frontend: a second connection is refused (the listener is
	// closed once the first is accepted).
	refused := false
	for deadline := time.Now().Add(5 * time.Second); !refused && time.Now().Before(deadline); {
		second, err := net.Dial("unix", r.path)
		if err != nil {
			refused = true
			break
		}
		_ = second.Close()
		time.Sleep(10 * time.Millisecond)
	}
	if !refused {
		t.Fatal("the listener still accepts after the first frontend")
	}
	_ = frontend.Close() // the frontend disconnects
	if err := r.wait(); err != nil {
		t.Fatalf("serve after the frontend disconnected: %v", err)
	}
}

func TestTheVhostUserDeviceEndsWithItsWorker(t *testing.T) {
	// Before a frontend connects.
	r := newVhostRig(t)
	_ = unix.Close(r.control)
	if err := r.wait(); err != nil {
		t.Fatalf("serve, control closed before a frontend: %v", err)
	}
	// With a frontend connected: its connection is closed too.
	r = newVhostRig(t)
	frontend, err := net.Dial("unix", r.path)
	if err != nil {
		t.Fatal(err)
	}
	defer frontend.Close()
	if got := r.send("R", socketpair(t, unix.SOCK_DGRAM)[0]); got != 'A' {
		t.Fatalf("replacement: %q", got)
	}
	_ = unix.Close(r.control)
	if err := r.wait(); err != nil {
		t.Fatalf("serve, control closed: %v", err)
	}
	_ = frontend.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := frontend.Read(make([]byte, 16)); err == nil {
		t.Fatalf("the frontend's connection stayed open (%d bytes)", n)
	}
}
