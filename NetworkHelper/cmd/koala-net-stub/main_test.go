package main

import "testing"

func TestSelfTest(t *testing.T) {
	if err := run([]string{"--self-test"}); err != nil {
		t.Fatalf("self-test failed: %v", err)
	}
}

func TestInjectedFailure(t *testing.T) {
	if err := run([]string{"--fail"}); err == nil {
		t.Fatal("expected injected failure")
	}
}

func TestUnknownArgument(t *testing.T) {
	if err := run([]string{"unexpected"}); err == nil {
		t.Fatal("expected an argument error")
	}
}
