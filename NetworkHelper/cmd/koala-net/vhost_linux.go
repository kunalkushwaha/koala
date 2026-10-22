//go:build linux

package main

import (
	"fmt"
	"net"
	"os"

	"github.com/koala-vm/koala/networkhelper/internal/vhostuser"
	"golang.org/x/sys/unix"
)

// L07F1: `koala-net --vhost-user` is a VM's network device on Linux, started
// by the worker under koala-confine. Cloud Hypervisor connects to the
// listening socket (FD 3, bound by the worker in its run); the device moves
// the guest's frames to and from FD 4, the worker's end of the manager's
// packet socketpair, whose other end is the session (`--production`). FD 5
// is a SOCK_SEQPACKET socket to the worker: a 1-byte "R" carrying one
// SOCK_DGRAM socket replaces the frames socket (the manager reattached a
// session) and is answered "A"; anything else is answered "E". Its EOF (the
// worker is gone) ends the device.
const (
	vhostListenerFD = 3
	vhostFramesFD   = 4
	vhostControlFD  = 5
)

func runVhostUser() error {
	// Confined, or nothing is accepted: the frontend shares guest memory.
	if err := verifyConfinement("/"); err != nil {
		return fmt.Errorf("koala-net is not confined: %w", err)
	}
	if err := socketOfType(vhostListenerFD, unix.SOCK_STREAM); err != nil {
		return fmt.Errorf("listener: %w", err)
	}
	if err := socketOfType(vhostFramesFD, unix.SOCK_DGRAM); err != nil {
		return fmt.Errorf("frames: %w", err)
	}
	if err := socketOfType(vhostControlFD, unix.SOCK_SEQPACKET); err != nil {
		return fmt.Errorf("control: %w", err)
	}
	listenerFile := os.NewFile(vhostListenerFD, "koala-vhost-listener")
	listener, err := net.FileListener(listenerFile)
	_ = listenerFile.Close()
	if err != nil {
		return fmt.Errorf("listener: %w", err)
	}
	frames, err := fileUnixConn(vhostFramesFD, "koala-vhost-frames")
	if err != nil {
		_ = listener.Close()
		return err
	}
	control, err := fileUnixConn(vhostControlFD, "koala-vhost-control")
	if err != nil {
		_ = listener.Close()
		_ = frames.Close()
		return err
	}
	return serveVhostUser(listener.(*net.UnixListener), frames, control)
}

// serveVhostUser accepts exactly one frontend on listener and serves it until
// it disconnects (nil), breaks the protocol (an error), or control ends.
func serveVhostUser(listener *net.UnixListener, frames, control *net.UnixConn) error {
	replacements := make(chan *net.UnixConn)
	gone, stop := make(chan struct{}), make(chan struct{})
	go readControl(control, replacements, gone, stop)
	defer func() { close(stop); _ = control.Close() }()

	accepted := make(chan *net.UnixConn, 1)
	go func() {
		conn, err := listener.AcceptUnix()
		if err != nil {
			conn = nil
		}
		accepted <- conn
	}()
	var frontend *net.UnixConn
	for frontend == nil {
		select {
		case frontend = <-accepted:
			_ = listener.Close() // exactly one frontend
			if frontend == nil {
				_ = frames.Close()
				return fmt.Errorf("no frontend connected")
			}
		case conn := <-replacements: // before the frontend: the new one is used
			_ = frames.Close()
			frames = conn
			acknowledge(control, 'A')
		case <-gone:
			_ = listener.Close()
			_ = frames.Close()
			return nil
		}
	}

	device := vhostuser.NewDevice(frontend, frames)
	type ended struct {
		stats vhostuser.Stats
		err   error
	}
	done := make(chan ended, 1)
	go func() {
		stats, err := device.Run()
		done <- ended{stats, err}
	}()
	for {
		select {
		case conn := <-replacements:
			device.ReplaceFrames(conn)
			acknowledge(control, 'A')
		case <-gone:
			_ = frontend.Close() // the worker is gone: so is the device
			result := <-done
			report(result.stats, nil)
			return nil
		case result := <-done:
			report(result.stats, result.err)
			return result.err
		}
	}
}

func report(stats vhostuser.Stats, err error) {
	fmt.Fprintf(os.Stderr, "koala-net: vhost-user device ended: tx %d rx %d tx-dropped %d rx-dropped %d, error %v\n",
		stats.TxFrames, stats.RxFrames, stats.TxDropped, stats.RxDropped, err)
}

// readControl turns valid "R" messages into replacements and answers every
// other message "E"; it closes gone when control ends, and stops when stop
// closes.
func readControl(control *net.UnixConn, replacements chan<- *net.UnixConn, gone, stop chan struct{}) {
	defer close(gone)
	buf := make([]byte, 16)
	oob := make([]byte, unix.CmsgSpace(4*4))
	for {
		n, oobn, flags, _, err := control.ReadMsgUnix(buf, oob)
		if err != nil || (n == 0 && oobn == 0) {
			return
		}
		fds := controlFDs(oob[:oobn])
		valid := n == 1 && buf[0] == 'R' && len(fds) == 1 && flags&(unix.MSG_CTRUNC|unix.MSG_TRUNC) == 0 &&
			socketOfType(fds[0], unix.SOCK_DGRAM) == nil
		if !valid {
			for _, fd := range fds {
				_ = unix.Close(fd)
			}
			acknowledge(control, 'E')
			continue
		}
		conn, err := fileUnixConn(fds[0], "koala-vhost-frames")
		if err != nil {
			acknowledge(control, 'E')
			continue
		}
		select {
		case replacements <- conn:
		case <-stop:
			_ = conn.Close()
			return
		}
	}
}

func controlFDs(oob []byte) []int {
	messages, err := unix.ParseSocketControlMessage(oob)
	if err != nil {
		return nil
	}
	var fds []int
	for _, m := range messages {
		if got, err := unix.ParseUnixRights(&m); err == nil {
			fds = append(fds, got...)
		}
	}
	return fds
}

func acknowledge(control *net.UnixConn, answer byte) { _, _ = control.Write([]byte{answer}) }

// socketOfType checks that fd is an AF_UNIX socket of the given type before
// anything wraps it.
func socketOfType(fd, kind int) error {
	got, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_TYPE)
	if err != nil || got != kind {
		return fmt.Errorf("descriptor %d is not a socket of type %d", fd, kind)
	}
	if domain, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_DOMAIN); err != nil || domain != unix.AF_UNIX {
		return fmt.Errorf("descriptor %d is not an AF_UNIX socket", fd)
	}
	return nil
}

func fileUnixConn(fd int, name string) (*net.UnixConn, error) {
	file := os.NewFile(uintptr(fd), name)
	if file == nil {
		return nil, fmt.Errorf("invalid descriptor %d", fd)
	}
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	unixConn, ok := conn.(*net.UnixConn)
	if !ok {
		_ = conn.Close()
		return nil, fmt.Errorf("%s is not a Unix socket", name)
	}
	return unixConn, nil
}
