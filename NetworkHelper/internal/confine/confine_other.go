//go:build !linux

// Package confine is koala-net's own confinement check on Linux (L04B3). On
// macOS the App Sandbox applies before main and the manager checks it
// (NetworkHelperConfinement), so there is nothing to check here.
package confine

// Verify is a no-op off Linux.
func Verify(string) error { return nil }
