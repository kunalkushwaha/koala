//go:build !linux

package main

import "errors"

// L07F1: the vhost-user device is Cloud Hypervisor's; macOS uses VZ's NIC.
func runVhostUser() error { return errors.New("--vhost-user is Linux only") }
