//go:build !linux

package main

// coreDumpsOff: macOS runs koala-net in the App Sandbox; L09D is Linux's.
func coreDumpsOff() error { return nil }
