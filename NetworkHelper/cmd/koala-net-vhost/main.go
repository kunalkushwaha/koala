//go:build linux

// koala-net-vhost (L03A, experiment): koala-net's unchanged policy session,
// fed by a vhost-user-net backend instead of an inherited packet descriptor.
// It listens on --socket (mode 0600), serves exactly one frontend (Cloud
// Hypervisor), and writes the session's events to stdout; with --control-stdin
// it reads the session's control messages from stdin. Production wiring
// is L07; this command is not installed.
package main

import (
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"syscall"

	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"github.com/koala-vm/koala/networkhelper/internal/session"
	"github.com/koala-vm/koala/networkhelper/internal/vhostuser"
)

func run(arguments []string) error {
	flags := flag.NewFlagSet("koala-net-vhost", flag.ContinueOnError)
	flags.SetOutput(os.Stderr)
	socketPath := flags.String("socket", "", "vhost-user socket to create (mode 0600)")
	policyPath := flags.String("policy", "", "policy JSON file")
	controlStdin := flags.Bool("control-stdin", false, "read the session's control messages from stdin (EOF closes the session)")
	if err := flags.Parse(arguments); err != nil {
		return err
	}
	if *socketPath == "" || *policyPath == "" || flags.NArg() != 0 {
		return fmt.Errorf("usage: koala-net-vhost --socket PATH --policy FILE")
	}
	raw, err := os.ReadFile(*policyPath)
	if err != nil {
		return err
	}
	compiled, err := policy.Parse(raw)
	if err != nil {
		return err
	}

	// The session's packet side: one end of a datagram socketpair, exactly as
	// the macOS provider hands koala-net its packet descriptor.
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return err
	}
	sessionSide, err := fileConn(pair[0], "koala-packet")
	if err != nil {
		return err
	}
	deviceSide, err := fileConn(pair[1], "koala-vhost-frames")
	if err != nil {
		return err
	}
	networkSession, err := session.New(compiled, sessionSide, os.Stdout, nil)
	if err != nil {
		return err
	}

	oldMask := syscall.Umask(0o177)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: *socketPath, Net: "unix"})
	syscall.Umask(oldMask)
	if err != nil {
		return err
	}
	listener.SetUnlinkOnClose(true)
	fmt.Fprintf(os.Stderr, "koala-net-vhost: listening on %s\n", *socketPath)

	// The session runs until the device ends, or, with --control-stdin, until
	// stdin closes; control messages (suspend, resume, close) come from stdin.
	var control io.Reader
	control, holdControl := io.Pipe()
	if *controlStdin {
		control = os.Stdin
	}
	sessionDone := make(chan error, 1)
	go func() { sessionDone <- networkSession.Run(control) }()

	frontend, err := listener.AcceptUnix()
	_ = listener.Close() // exactly one frontend
	if err != nil {
		_ = holdControl.Close()
		return err
	}
	type served struct {
		stats vhostuser.Stats
		err   error
	}
	deviceDone := make(chan served, 1)
	go func() {
		stats, err := vhostuser.Serve(frontend, deviceSide.(*net.UnixConn))
		deviceDone <- served{stats, err}
	}()

	// Whichever ends first ends the other, as koala-net exits when its
	// control closes: the session (control closed or packet side failed) or
	// the device (the frontend went away or broke the protocol).
	var result served
	select {
	case result = <-deviceDone:
		_ = deviceSide.Close()
		_ = holdControl.Close()
		networkSession.Close("device-ended")
		if !*controlStdin {
			<-sessionDone
		}
	case <-sessionDone:
		_ = frontend.Close()
		_ = deviceSide.Close()
		result = <-deviceDone
	}
	_ = frontend.Close()
	fmt.Fprintf(os.Stderr, "koala-net-vhost: device ended: tx %d rx %d rx-dropped %d, error %v\n",
		result.stats.TxFrames, result.stats.RxFrames, result.stats.RxDropped, result.err)
	return result.err
}

func fileConn(fd int, name string) (net.Conn, error) {
	file := os.NewFile(uintptr(fd), name)
	defer file.Close()
	return net.FileConn(file)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "koala-net-vhost: %v\n", err)
		os.Exit(1)
	}
}
