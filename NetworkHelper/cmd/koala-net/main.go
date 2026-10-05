package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"

	"github.com/koala-vm/koala/networkhelper/internal/contract"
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
	if err := flags.Parse(arguments); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", flags.Args())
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

func runProduction(packetFD, lifecycleFD int) error {
	if packetFD != 3 || lifecycleFD != 4 {
		return fmt.Errorf("production descriptors must be packet=3 lifecycle=4")
	}
	packetFile := os.NewFile(uintptr(packetFD), "koala-packet")
	lifecycle := os.NewFile(uintptr(lifecycleFD), "koala-lifecycle")
	if packetFile == nil || lifecycle == nil {
		return fmt.Errorf("invalid production descriptor")
	}
	defer lifecycle.Close()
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
	events := contract.NewEventWriter(lifecycle, activation.RunID, activation.RouteRevision)
	networkSession, err := session.New(compiled, packet, events, nil)
	if err != nil {
		_ = packet.Close()
		reportStartFailure(events, err)
		return err
	}
	return networkSession.Run(reader)
}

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

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "koala-net: %v\n", err)
		os.Exit(1)
	}
}
