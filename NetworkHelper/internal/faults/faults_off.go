//go:build !koalafaults

// Package faults holds koala-net's crash points (S04A2B3a). Outside fault
// builds they do nothing, and the binary carries no trace of the switch.
package faults

// Hit does nothing outside fault builds.
func Hit(string) {}
