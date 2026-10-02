package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"runtime"
)

var version = "development"

type report struct {
	Component     string `json:"component"`
	SchemaVersion int    `json:"schemaVersion"`
	Status        string `json:"status"`
	Version       string `json:"version"`
	GOOS          string `json:"goos"`
	GOARCH        string `json:"goarch"`
}

func run(arguments []string) error {
	flags := flag.NewFlagSet("koala-net-stub", flag.ContinueOnError)
	flags.SetOutput(os.Stderr)
	selfTest := flags.Bool("self-test", false, "run the deterministic build-path check")
	fail := flags.Bool("fail", false, "return a failure for runner validation")
	if err := flags.Parse(arguments); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", flags.Args())
	}
	if *fail {
		return fmt.Errorf("injected failure")
	}
	status := "ready"
	if *selfTest {
		status = "ok"
	}
	return json.NewEncoder(os.Stdout).Encode(report{
		Component:     "koala-net-stub",
		SchemaVersion: 1,
		Status:        status,
		Version:       version,
		GOOS:          runtime.GOOS,
		GOARCH:        runtime.GOARCH,
	})
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "koala-net-stub: %v\n", err)
		os.Exit(1)
	}
}
