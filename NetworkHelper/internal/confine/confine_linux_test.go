//go:build linux

package confine

import (
	"os"
	"strings"
	"testing"
)

// The test process is not confined by Koala, so Verify must refuse it, with
// the first missing layer named (in Docker an outer filter may already give
// seccomp mode 2 and no_new_privs may be unset; on a bare host, mode 0).
func TestVerifyRefusesAnUnconfinedProcess(t *testing.T) {
	home, _ := os.UserHomeDir()
	err := Verify(home)
	if err == nil {
		t.Fatal("an unconfined process passed Verify")
	}
	for _, reason := range []string{"no_new_privs is not set", "no seccomp filter", "Koala's seccomp filter is not installed"} {
		if strings.Contains(err.Error(), reason) {
			return
		}
	}
	t.Fatalf("unexpected reason: %v", err)
}

// The canary must equal CKoalaSystem's KOALA_SECCOMP_CANARY_ERRNO (EOWNERDEAD).
func TestCanaryMatchesKoalaSystem(t *testing.T) {
	header, err := os.ReadFile("../../../Sources/CKoalaSystem/include/CKoalaSystem.h")
	if err != nil {
		t.Skip("CKoalaSystem.h not reachable from here: ", err)
	}
	if !strings.Contains(string(header), "#define KOALA_SECCOMP_CANARY_ERRNO EOWNERDEAD") || CanaryErrno != 130 {
		t.Fatalf("the canary errno differs from KoalaSystem's (Go %d)", CanaryErrno)
	}
}
