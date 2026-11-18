package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"syscall"

	"github.com/koala-vm/koala/networkhelper/internal/confine"
	"github.com/koala-vm/koala/networkhelper/internal/contract"
	"github.com/koala-vm/koala/networkhelper/internal/faults"
	"github.com/koala-vm/koala/networkhelper/internal/policy"
	"github.com/koala-vm/koala/networkhelper/internal/session"
)

func run(arguments []string) error {
	flags := flag.NewFlagSet("koala-net", flag.ContinueOnError)
	flags.SetOutput(os.Stderr)
	packetFD := flags.Int("packet-fd", 3, "connected datagram packet descriptor")
	controlFD := flags.Int("control-fd", 4, "host-only control descriptor")
	policyFD := flags.Int("policy-fd", 5, "immutable policy descriptor")
	lifecycleFD := flags.Int("lifecycle-fd", 4, "production lifecycle descriptor")
	production := flags.Bool("production", false, "use frozen production lifecycle protocol")
	vhostUser := flags.Bool("vhost-user", false, "serve a VM's vhost-user network device (Linux, L07F1)")
	if err := flags.Parse(arguments); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", flags.Args())
	}
	if !*vhostUser {
		if err := coreDumpsOff(); err != nil {
			return fmt.Errorf("cannot turn core dumps off: %w", err)
		}
	}
	if *vhostUser {
		if *production {
			return fmt.Errorf("--vhost-user and --production are separate processes")
		}
		return runVhostUser()
	}
	if *production {
		return runProduction(*packetFD, *lifecycleFD)
	}
	if *packetFD < 3 || *controlFD < 3 || *policyFD < 3 {
		return fmt.Errorf("all inherited descriptors must be >= 3")
	}
	if *packetFD == *controlFD || *packetFD == *policyFD || *controlFD == *policyFD {
		return fmt.Errorf("inherited descriptors must be distinct")
	}

	policyFile := os.NewFile(uintptr(*policyFD), "koala-policy")
	if policyFile == nil {
		return fmt.Errorf("invalid policy descriptor")
	}
	defer policyFile.Close()
	raw, err := io.ReadAll(io.LimitReader(policyFile, (1<<20)+1))
	if err != nil {
		return fmt.Errorf("read policy: %w", err)
	}
	if len(raw) > 1<<20 {
		return fmt.Errorf("policy exceeds 1 MiB")
	}
	compiled, err := policy.Parse(raw)
	if err != nil {
		return err
	}

	packetFile := os.NewFile(uintptr(*packetFD), "koala-packet")
	if packetFile == nil {
		return fmt.Errorf("invalid packet descriptor")
	}
	packet, err := net.FileConn(packetFile)
	_ = packetFile.Close()
	if err != nil {
		return fmt.Errorf("open packet descriptor: %w", err)
	}
	control := os.NewFile(uintptr(*controlFD), "koala-control")
	if control == nil {
		_ = packet.Close()
		return fmt.Errorf("invalid control descriptor")
	}
	defer control.Close()

	networkSession, err := session.New(compiled, packet, os.Stdout, nil)
	if err != nil {
		_ = packet.Close()
		return err
	}
	return networkSession.Run(control)
}

func runProduction(packetFD, lifecycleFD int) (err error) {
	if packetFD != 3 || lifecycleFD != 4 {
		return fmt.Errorf("production descriptors must be packet=3 lifecycle=4")
	}
	packetFile := os.NewFile(uintptr(packetFD), "koala-packet")
	lifecycle := os.NewFile(uintptr(lifecycleFD), "koala-lifecycle")
	if packetFile == nil || lifecycle == nil {
		return fmt.Errorf("invalid production descriptor")
	}
	// #485 N1: the failure is on stderr before the lifecycle closes. The
	// manager reads the stderr file as soon as it sees the lifecycle end, so
	// a line printed after the close (by main, say) can come too late, and
	// the manager would report a bare "lifecycle EOF".
	defer func() {
		if err != nil {
			fmt.Fprintf(os.Stderr, "koala-net: %v\n", err)
			err = reported{err}
		}
		_ = lifecycle.Close()
	}()
	packet, err := net.FileConn(packetFile)
	_ = packetFile.Close()
	if err != nil {
		return fmt.Errorf("open packet descriptor: %w", err)
	}
	reader := bufio.NewReader(lifecycle)
	activation, compiled, err := contract.ReadActivation(reader)
	if err != nil {
		_ = packet.Close()
		return err
	}
	faults.Hit("net.activation-read")
	events := contract.NewEventWriter(lifecycle, activation.RunID, activation.RouteRevision)
	// L04B3: confined, or no guest input is read. The activation came from
	// the manager; the packet descriptor carries the guest's frames. "/" is
	// never in koala-net's profile.
	if err := verifyConfinement("/"); err != nil {
		_ = packet.Close()
		err = fmt.Errorf("koala-net is not confined: %w", err)
		reportStartFailure(events, err)
		return err
	}
	networkSession, err := session.New(compiled, packet, events, nil)
	if err != nil {
		_ = packet.Close()
		reportStartFailure(events, err)
		return err
	}
	faults.Hit("net.listeners-bound")
	if len(activation.Brokers) > 0 {
		// B01A2: the koala-broker channel, inherited as FD 5.
		channel, err := brokerChannel()
		if err != nil {
			networkSession.Close("start-failed")
			reportStartFailure(events, err)
			return err
		}
		networkSession.AttachBroker(channel)
	}
	return networkSession.Run(reader)
}

func brokerChannel() (*net.UnixConn, error) {
	// Check the descriptor before wrapping it: if the manager did not pass
	// FD 5, that number may belong to the Go runtime itself (its kqueue is
	// typically the first free descriptor), and wrapping or closing it would
	// break the process. Only an AF_UNIX socket of the contract's type is
	// accepted.
	fd := contract.BrokerChannelFD
	var stat syscall.Stat_t
	if err := syscall.Fstat(fd, &stat); err != nil || stat.Mode&syscall.S_IFMT != syscall.S_IFSOCK {
		return nil, fmt.Errorf("broker channel descriptor %d is not a socket", fd)
	}
	if kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE); err != nil || kind != contract.BrokerChannelSocketType {
		return nil, fmt.Errorf("broker channel descriptor %d is not the broker channel's socket type", fd)
	}
	if name, err := syscall.Getsockname(fd); err != nil {
		return nil, fmt.Errorf("broker channel descriptor %d: %v", fd, err)
	} else if _, unix := name.(*syscall.SockaddrUnix); !unix {
		return nil, fmt.Errorf("broker channel descriptor %d is not an AF_UNIX socket", fd)
	}
	file := os.NewFile(uintptr(fd), "koala-broker-channel")
	if file == nil {
		return nil, fmt.Errorf("invalid broker channel descriptor")
	}
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		return nil, fmt.Errorf("open broker channel: %w", err)
	}
	unix, ok := conn.(*net.UnixConn)
	if !ok {
		_ = conn.Close()
		return nil, fmt.Errorf("broker channel is not a Unix socket")
	}
	return unix, nil
}

// verifyConfinement is koala-net's own check (L04B3). Only this package's
// test binary replaces it, for its in-process stand-in helpers; the
// production binary has no other value.
var verifyConfinement = confine.Verify

// reportStartFailure tells the manager why the session never became ready
// (for example a publish bind collision) with a `closed` event, so the
// failure is attributable rather than a bare lifecycle EOF.
func reportStartFailure(events io.Writer, err error) {
	message := err.Error()
	if len(message) > 512 {
		message = message[:512]
	}
	encoded, marshalErr := json.Marshal(map[string]any{
		"kind": "closed", "reason": "start-failed", "error": message})
	if marshalErr == nil {
		_, _ = events.Write(encoded)
	}
}

// reported is a failure runProduction already put on stderr (#485 N1).
type reported struct{ error }

func (r reported) Unwrap() error { return r.error }

// sayFailure puts koala-net's failure on stderr, the helper's diagnostics
// log, unless runProduction already did.
func sayFailure(err error) {
	var already reported
	if errors.As(err, &already) {
		return
	}
	fmt.Fprintf(os.Stderr, "koala-net: %v\n", err)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		sayFailure(err)
		os.Exit(1)
	}
}
