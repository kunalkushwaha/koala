//go:build linux

package confine

import "unsafe"

func unsafePointer(value *uint32) unsafe.Pointer { return unsafe.Pointer(value) }
