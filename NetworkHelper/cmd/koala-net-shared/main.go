package main

import (
	"bufio"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sync"

	"github.com/koala-vm/koala/networkhelper/internal/session"
	"github.com/koala-vm/koala/networkhelper/internal/shared"
)

const maxRecordBytes = 1 << 20

type runningSession struct {
	control *io.PipeWriter
	done    <-chan error
}

func readRecord(reader *bufio.Reader) ([]byte, error) {
	data, err := reader.ReadBytes('\n')
	if len(data) > maxRecordBytes {
		return nil, fmt.Errorf("control record exceeds 1 MiB")
	}
	if err != nil && !(err == io.EOF && len(data) > 0) {
		return nil, err
	}
	return data, nil
}

func run(arguments []string, input io.Reader, output io.Writer) error {
	flags := flag.NewFlagSet("koala-net-shared", flag.ContinueOnError)
	flags.SetOutput(os.Stderr)
	sessionCount := flags.Int("session-count", 0, "number of inherited packet descriptors")
	if err := flags.Parse(arguments); err != nil {
		return err
	}
	if flags.NArg() != 0 || *sessionCount < 1 || *sessionCount > 256 {
		return fmt.Errorf("session-count must be between 1 and 256 with no positional arguments")
	}

	reader := bufio.NewReaderSize(io.LimitReader(input, 16<<20), 64<<10)
	manifestData, err := readRecord(reader)
	if err != nil {
		return fmt.Errorf("read manifest: %w", err)
	}
	items, err := shared.ParseManifest(manifestData, *sessionCount)
	if err != nil {
		return err
	}
	mux := shared.NewEventMux(output)
	running := make(map[string]runningSession, len(items))
	known := make(map[string]struct{}, len(items))
	var wait sync.WaitGroup
	defer func() {
		for _, item := range running {
			_ = item.control.Close()
		}
		wait.Wait()
	}()
	for _, item := range items {
		packetFile := os.NewFile(uintptr(item.PacketFD), "koala-shared-packet-"+item.SessionID)
		if packetFile == nil {
			return fmt.Errorf("session %q has invalid packet descriptor", item.SessionID)
		}
		packet, openErr := net.FileConn(packetFile)
		_ = packetFile.Close()
		if openErr != nil {
			return fmt.Errorf("session %q packet descriptor: %w", item.SessionID, openErr)
		}
		networkSession, sessionErr := session.New(item.Policy, packet, mux.Writer(item.SessionID), nil)
		if sessionErr != nil {
			_ = packet.Close()
			return fmt.Errorf("session %q: %w", item.SessionID, sessionErr)
		}
		controlReader, controlWriter := io.Pipe()
		done := make(chan error, 1)
		wait.Add(1)
		go func() {
			defer wait.Done()
			done <- networkSession.Run(controlReader)
			close(done)
		}()
		running[item.SessionID] = runningSession{control: controlWriter, done: done}
		known[item.SessionID] = struct{}{}
	}

	for {
		raw, err := readRecord(reader)
		if err != nil {
			if err == io.EOF {
				return nil
			}
			return fmt.Errorf("read control stream: %w", err)
		}
		control, err := shared.ParseControl(raw, known)
		if err != nil {
			return err
		}
		data, err := shared.EncodeSessionControl(control)
		if err != nil {
			return err
		}
		selected := running[control.SessionID]
		if _, err := selected.control.Write(data); err != nil {
			return fmt.Errorf("session %q control: %w", control.SessionID, err)
		}
		if control.Command == "close" {
			_ = selected.control.Close()
			if err := <-selected.done; err != nil {
				return fmt.Errorf("session %q close: %w", control.SessionID, err)
			}
			delete(running, control.SessionID)
			delete(known, control.SessionID)
			if len(running) == 0 {
				return nil
			}
		}
	}
}

func main() {
	if err := run(os.Args[1:], os.Stdin, os.Stdout); err != nil {
		fmt.Fprintf(os.Stderr, "koala-net-shared: %v\n", err)
		os.Exit(1)
	}
}
