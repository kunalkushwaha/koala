//go:build koalafaults

// Package faults holds koala-net's crash points (S04A2B3a). This file is
// compiled only with `-tags koalafaults`; release builds pass no tags.
package faults

import (
	"fmt"
	"os"
)

// Hit ends the process at POINT when the manager handed it over in
// KOALA_FAULT_POINT, saying so on stderr (the helper's diagnostics log).
func Hit(point string) {
	if os.Getenv("KOALA_FAULT_POINT") == point {
		fmt.Fprintf(os.Stderr, "koala-net: fault point %s\n", point)
		os.Exit(86)
	}
}
