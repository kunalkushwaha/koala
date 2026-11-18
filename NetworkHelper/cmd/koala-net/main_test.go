package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// S01B1 AC4: the production helper process owns its published listeners;
// killing it releases them at once.

func TestMain(m *testing.M) {
	if os.Getenv("KOALA_NET_TEST_HELPER") == "1" {
		// L04B3: the test binary stands in for koala-net unconfined; only the
		// confinement test keeps the real check.
		if os.Getenv("KOALA_NET_TEST_KEEP_CONFINEMENT") != "1" {
			verifyConfinement = func(string) error { return nil }
		}
		if err := run(os.Args[1:]); err != nil {
			// #485 N1: a late exit, as a loaded host may give the real one.
			if os.Getenv("KOALA_NET_TEST_LATE_EXIT") == "1" {
				time.Sleep(200 * time.Millisecond)
			}
			sayFailure(err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func activationLine(publish string) []byte {
	return []byte(`{"schemaVersion":2,"policySchemaVersion":2,"vmId":"vm-1","runId":"run-1",` +
		`"specGeneration":1,"routeRevision":1,"policyDigest":"sha256:` + strings.Repeat("3", 64) + `",` +
		`"internet":false,"guest":{"ipv4":"192.168.127.2","mac":"5a:94:ef:e4:0c:ee"},` +
		`"gateway":{"ipv4":"192.168.127.1","mac":"5a:94:ef:e4:0c:dd"},"prohibitedPrefixes":[],` +
		`"protectedPrefixes":[],"hostPrefixes":[],"grants":[],"aliases":[],` +
		`"dns":{"maxAnswers":8,"queryTimeoutMilliseconds":1000,"maxConcurrentLookups":2},` +
		`"quotas":{"maxFlows":8,"maxPendingDials":2},"publish":` + publish + `,` +
		`"descriptors":{"packet-socket":3,"network-lifecycle":4}}` + "\n")
}

type helperProcess struct {
	cmd       *exec.Cmd
	lifecycle *os.File
	events    *bufio.Reader
	stderr    *lockedBuffer
}

// lockedBuffer is the child's stderr: exec copies into it from its own
// goroutine, so reads take the same lock (S01E).
type lockedBuffer struct {
	mu sync.Mutex
	b  strings.Builder
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func startHelper(t *testing.T, publish string, environment ...string) *helperProcess {
	t.Helper()
	packet, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	lifecycle, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	child := []*os.File{os.NewFile(uintptr(packet[1]), "packet"), os.NewFile(uintptr(lifecycle[1]), "lifecycle")}
	cmd := exec.Command(os.Args[0], "--production")
	cmd.Env = append(append(os.Environ(), "KOALA_NET_TEST_HELPER=1"), environment...)
	cmd.ExtraFiles = child
	stderr := &lockedBuffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	for _, file := range child {
		_ = file.Close()
	}
	packetHost := os.NewFile(uintptr(packet[0]), "packet-host")
	t.Cleanup(func() { _ = packetHost.Close() })
	host := os.NewFile(uintptr(lifecycle[0]), "lifecycle-host")
	t.Cleanup(func() { _ = host.Close(); _ = cmd.Process.Kill(); _, _ = cmd.Process.Wait() })
	if _, err := host.Write(activationLine(publish)); err != nil {
		t.Fatal(err)
	}
	return &helperProcess{cmd: cmd, lifecycle: host, events: bufio.NewReader(host), stderr: stderr}
}

func (h *helperProcess) ready(t *testing.T) []map[string]any {
	t.Helper()
	_ = h.lifecycle.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, err := h.events.ReadBytes('\n')
	if err != nil {
		t.Fatalf("no ready event: %v; stderr %s", err, h.stderr.String())
	}
	var event struct {
		Kind   string `json:"kind"`
		Detail struct {
			Published []map[string]any `json:"published"`
		} `json:"detail"`
	}
	if err := json.Unmarshal(line, &event); err != nil || event.Kind != "ready" {
		t.Fatalf("first event %s (%v)", line, err)
	}
	return event.Detail.Published
}

func lsofOwns(t *testing.T, pid, port int) bool {
	t.Helper()
	path, err := exec.LookPath("lsof") // /usr/sbin on macOS, /usr/bin on Linux
	if err != nil {
		t.Fatalf("lsof: %v", err)
	}
	output, _ := exec.Command(path, "-nP", "-a", "-p", fmt.Sprint(pid),
		fmt.Sprintf("-i:%d", port)).CombinedOutput()
	return strings.Contains(string(output), fmt.Sprintf(":%d", port))
}

func TestHelperProcessOwnsListenersAndKillReleasesThem(t *testing.T) {
	helper := startHelper(t, `[{"protocol":"tcp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":0,"guestPort":80},`+
		`{"protocol":"udp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":0,"guestPort":53}]`)
	published := helper.ready(t)
	if len(published) != 2 {
		t.Fatalf("published %v", published)
	}
	tcpPort, udpPort := int(published[0]["hostPort"].(float64)), int(published[1]["hostPort"].(float64))
	pid := helper.cmd.Process.Pid
	if runtime.GOOS == "linux" {
		// L19A: on Linux the policy session is not dumpable (L09D), so even
		// its own user can't read /proc/PID/fd and lsof sees none of its
		// sockets. While it lives, the ports can't be bound: it holds them.
		if listener, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", tcpPort)); err == nil {
			_ = listener.Close()
			t.Fatalf("TCP port %d is free while helper %d runs", tcpPort, pid)
		}
		if conn, err := net.ListenPacket("udp4", fmt.Sprintf("127.0.0.1:%d", udpPort)); err == nil {
			_ = conn.Close()
			t.Fatalf("UDP port %d is free while helper %d runs", udpPort, pid)
		}
	} else if !lsofOwns(t, pid, tcpPort) || !lsofOwns(t, pid, udpPort) {
		t.Fatalf("lsof does not show helper %d owning %d/%d", pid, tcpPort, udpPort)
	}
	if err := helper.cmd.Process.Signal(syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	_, _ = helper.cmd.Process.Wait()
	listener, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", tcpPort))
	if err != nil {
		t.Fatalf("TCP port still held after SIGKILL: %v", err)
	}
	_ = listener.Close()
	conn, err := net.ListenPacket("udp4", fmt.Sprintf("127.0.0.1:%d", udpPort))
	if err != nil {
		t.Fatalf("UDP port still held after SIGKILL: %v", err)
	}
	_ = conn.Close()
}

func TestHelperCollisionFailsBeforeReady(t *testing.T) {
	occupied, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()
	port := occupied.Addr().(*net.TCPAddr).Port
	free, _ := net.ListenPacket("udp4", "127.0.0.1:0")
	freePort := free.LocalAddr().(*net.UDPAddr).Port
	_ = free.Close()
	helper := startHelper(t, fmt.Sprintf(`[{"protocol":"udp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":%d,"guestPort":53},`+
		`{"protocol":"tcp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":%d,"guestPort":80}]`, freePort, port))
	_ = helper.lifecycle.SetReadDeadline(time.Now().Add(10 * time.Second))
	// S01B2B: the only event is `closed`, naming the bind failure; never ready.
	line, err := helper.events.ReadBytes('\n')
	if err != nil {
		t.Fatalf("no closed event: %v; stderr %s", err, helper.stderr.String())
	}
	var event struct {
		Kind     string            `json:"kind"`
		Sequence int               `json:"sequence"`
		Detail   map[string]string `json:"detail"`
	}
	if err := json.Unmarshal(line, &event); err != nil || event.Kind != "closed" || event.Sequence != 1 ||
		event.Detail["reason"] != "start-failed" ||
		!strings.Contains(event.Detail["error"], fmt.Sprintf("127.0.0.1:%d: bind: address already in use", port)) {
		t.Fatalf("collision event %s (%v)", line, err)
	}
	if extra, err := helper.events.ReadBytes('\n'); err == nil {
		t.Fatalf("helper emitted %s after closing", extra)
	}
	_ = helper.cmd.Wait() // the exit, and the end of exec's copy into stderr
	state := helper.cmd.ProcessState
	if state == nil || state.Success() || !strings.Contains(helper.stderr.String(), "address already in use") {
		t.Fatalf("exit %v stderr %q", state, helper.stderr.String())
	}
	conn, err := net.ListenPacket("udp4", fmt.Sprintf("127.0.0.1:%d", freePort))
	if err != nil {
		t.Fatalf("rolled-back UDP listener leaked: %v", err)
	}
	_ = conn.Close()
}

// L04B3: unconfined, the helper refuses before it reads any guest frame, and
// says why in its start-failure event.
func TestAnUnconfinedHelperRefusesBeforeReadingGuestInput(t *testing.T) {
	helper := startHelper(t, "[]", "KOALA_NET_TEST_KEEP_CONFINEMENT=1")
	line, err := helper.events.ReadString('\n')
	if runtime.GOOS != "linux" {
		t.Skip("koala-net checks its own confinement on Linux only (macOS: the App Sandbox)")
	}
	if err != nil || !strings.Contains(line, `"reason":"start-failed"`) || !strings.Contains(line, "koala-net is not confined") {
		t.Fatalf("event %q (%v), stderr %q", line, err, helper.stderr.String())
	}
}

// #485 N1: a helper that refuses its activation says why on stderr before
// its lifecycle closes, so the manager, which reads the stderr file as soon
// as it sees the lifecycle end, never finds it empty. Stderr is a plain file
// here, as the manager's diagnostics log is, so no copy goroutine hides the
// order.
// The helper exits late here, as a loaded host may make it, which is the
// window the manager used to lose.
func TestARefusedActivationIsOnStderrBeforeTheLifecycleEnds(t *testing.T) {
	for round := 0; round < 5; round++ {
		packet, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		lifecycle, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		// Only the child's descriptors 3 and 4 may hold the helper's ends, as
		// the manager's spawn makes sure; macOS's socketpair has no CLOEXEC.
		for _, fd := range []int{packet[0], packet[1], lifecycle[0], lifecycle[1]} {
			syscall.CloseOnExec(fd)
		}
		stderr, err := os.CreateTemp(t.TempDir(), "stderr")
		if err != nil {
			t.Fatal(err)
		}
		child := []*os.File{os.NewFile(uintptr(packet[1]), "packet"), os.NewFile(uintptr(lifecycle[1]), "lifecycle")}
		cmd := exec.Command(os.Args[0], "--production")
		cmd.Env = append(os.Environ(), "KOALA_NET_TEST_HELPER=1", "KOALA_NET_TEST_LATE_EXIT=1")
		cmd.ExtraFiles = child
		cmd.Stderr = stderr
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		for _, file := range child {
			_ = file.Close()
		}
		packetHost := os.NewFile(uintptr(packet[0]), "packet-host")
		host := os.NewFile(uintptr(lifecycle[0]), "lifecycle-host")
		// A refused activation: its schema is one koala-net doesn't read.
		refused := strings.Replace(string(activationLine("[]")), `"schemaVersion":2`, `"schemaVersion":9`, 1)
		if _, err := host.Write([]byte(refused)); err != nil {
			t.Fatal(err)
		}
		_ = host.SetReadDeadline(time.Now().Add(10 * time.Second))
		rest, err := bufio.NewReader(host).ReadBytes('\n')
		if err == nil || len(rest) != 0 {
			t.Fatalf("round %d: expected the lifecycle to end with no event, got %q (%v)", round, rest, err)
		}
		// Read at once, before the exit: the manager doesn't wait for it.
		seen, _ := os.ReadFile(stderr.Name())
		_ = cmd.Wait()
		_ = host.Close()
		_ = packetHost.Close()
		_ = stderr.Close()
		if !strings.Contains(string(seen), "koala-net: unsupported activation schema\n") {
			t.Fatalf("round %d: stderr at the lifecycle's end was %q", round, seen)
		}
		after, _ := os.ReadFile(stderr.Name())
		if strings.Count(string(after), "koala-net: ") != 1 {
			t.Fatalf("round %d: the refusal should be said once, stderr %q", round, after)
		}
	}
}
