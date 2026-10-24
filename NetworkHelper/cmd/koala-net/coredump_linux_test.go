//go:build linux

package main

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

// L09D: the session (any mode but --vhost-user) is not dumpable once run
// starts; the vhost-user device stays dumpable. Each in a child process.
func TestCoreDumpsOffForTheSessionOnly(t *testing.T) {
	if os.Getenv("KOALA_NET_L09D_CHILD") != "" {
		// Bad descriptors: run fails after turning core dumps off (or, with
		// --vhost-user, at its confinement check).
		_ = run(strings.Fields(os.Getenv("KOALA_NET_L09D_CHILD")))
		value, err := dumpable()
		if err != nil {
			os.Exit(3)
		}
		if value {
			os.Exit(1)
		}
		os.Exit(0)
	}
	for _, c := range []struct {
		args     string
		dumpable bool
	}{{"--packet-fd 30 --control-fd 31 --policy-fd 32", false}, {"--production", false}, {"--vhost-user", true}} {
		command := exec.Command(os.Args[0], "-test.run", "^TestCoreDumpsOffForTheSessionOnly$")
		command.Env = append(os.Environ(), "KOALA_NET_L09D_CHILD="+c.args)
		err := command.Run()
		code := 0
		if exit, ok := err.(*exec.ExitError); ok {
			code = exit.ExitCode()
		} else if err != nil {
			t.Fatalf("%s: %v", c.args, err)
		}
		if want := map[bool]int{false: 0, true: 1}[c.dumpable]; code != want {
			t.Errorf("koala-net %s: child exit %d, want %d (1: dumpable, 0: not)", c.args, code, want)
		}
	}
}
