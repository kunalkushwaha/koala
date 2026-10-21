//go:build linux

// Package confine is koala-net's own confinement check (L04B3, ADR 0006): on
// Linux the manager starts it under no_new_privs, one Landlock domain and
// Koala's seccomp filter (KoalaSystem's spawnConfined), and koala-net checks
// that before it reads any guest input. It mirrors KoalaSystem's
// verifyConfined, including the canary convention.
package confine

import (
	"errors"
	"fmt"

	"golang.org/x/sys/unix"
)

// CanaryErrno is the errno Koala's seccomp filter answers getcpu with, and
// no other sandbox does (CKoalaSystem's KOALA_SECCOMP_CANARY_ERRNO).
const CanaryErrno = unix.EOWNERDEAD

// Verify returns nil only if this process has no_new_privs, Koala's seccomp
// filter (the canary: an outer filter, a container's or systemd's, also gives
// seccomp mode 2), and a Landlock domain that refuses opening probe with
// EACCES. Otherwise it returns the first reason it is not confined.
func Verify(probe string) error {
	nnp, err := unix.PrctlRetInt(unix.PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0)
	if err != nil {
		return fmt.Errorf("cannot read no_new_privs: %w", err)
	}
	if nnp != 1 {
		return errors.New("no_new_privs is not set")
	}
	mode, err := unix.PrctlRetInt(unix.PR_GET_SECCOMP, 0, 0, 0, 0)
	if err != nil {
		return fmt.Errorf("cannot read the seccomp mode: %w", err)
	}
	if mode != 2 {
		return fmt.Errorf("no seccomp filter is installed (mode %d)", mode)
	}
	var cpu, node uint32
	_, _, errno := unix.RawSyscall(unix.SYS_GETCPU, uintptr(unsafePointer(&cpu)), uintptr(unsafePointer(&node)), 0)
	if errno != CanaryErrno {
		return errors.New("Koala's seccomp filter is not installed (an outer filter is not enough)")
	}
	fd, err := unix.Open(probe, unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err == nil {
		_ = unix.Close(fd)
		return fmt.Errorf("Landlock does not refuse %s", probe)
	}
	if !errors.Is(err, unix.EACCES) {
		return fmt.Errorf("opening %s failed with %v, not Landlock's EACCES", probe, err)
	}
	return nil
}
