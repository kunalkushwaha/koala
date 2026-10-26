//go:build linux

package main

import "golang.org/x/sys/unix"

// coreDumpsOff (L09D): the policy session is not dumpable, so the kernel
// writes no core of it (a crash-handler pipe ignores RLIMIT_CORE). The
// vhost-user device stays dumpable: its supervising koala-confine needs
// ptrace access to it; it inherits the manager's coredump_filter 0.
func coreDumpsOff() error { return unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0) }

// dumpable reports PR_GET_DUMPABLE.
func dumpable() (bool, error) {
	value, err := unix.PrctlRetInt(unix.PR_GET_DUMPABLE, 0, 0, 0, 0)
	return value == 1, err
}
