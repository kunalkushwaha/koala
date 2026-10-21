// L02C3 (ADR 0006): the full (Docker) profile on Cloud Hypervisor, driven as
// F08 drives it on VZ (F08Guest.start, F08VMM, F08BootExtension). Prints one
// PASS/FAIL line per check and a RESULT line. Feasibility only.
//
// Usage: FullHarness --kernel PATH --initfs PATH --full-root PATH --control-root PATH
//          --control-writable-dir DIR --ch PATH --runtime-root DIR --tap NAME --boot-log-dir DIR
import CloudHypervisor
import Containerization
import ContainerizationExtras
import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: plumbing

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok { print("PASS \(name)"); passed += 1 } else { print("FAIL \(name)\(detail().isEmpty ? "" : ": \(detail())")"); failed += 1 }
    fflush(nil)
}
func note(_ text: String) { print("  \(text)"); fflush(nil) }
func argument(_ name: String) -> String {
    let values = CommandLine.arguments
    guard let index = values.firstIndex(of: name), index + 1 < values.count else {
        print("usage: FullHarness --kernel PATH --initfs PATH --full-root PATH --control-root PATH "
              + "--control-writable-dir DIR --ch PATH --runtime-root DIR --tap NAME --boot-log-dir DIR")
        exit(2)
    }
    return values[index + 1]
}

final class Buffer: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func write(_ chunk: Data) throws { lock.withLock { if data.count < 4 << 20 { data.append(chunk) } } }
    func close() throws {}
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
struct Result { let status: Int32; let out: String; let err: String
    var trimmed: String { out.trimmingCharacters(in: .whitespacesAndNewlines) } }

/// A command in the control container (Alpine, all capabilities).
func control(_ c: LinuxContainer, _ arguments: [String], timeout: Int64 = 120) async throws -> Result {
    let out = Buffer(), err = Buffer()
    let process = try await c.exec("x-\(UUID().uuidString.prefix(8))") { config in
        config.arguments = arguments
        config.capabilities = .allCapabilities
        config.stdout = out
        config.stderr = err
    }
    try await process.start()
    let status = try await process.wait(timeoutInSeconds: timeout)
    try? await process.delete()
    return Result(status: status.exitCode, out: out.text, err: err.text)
}
/// A shell command in the full system (systemd's view), through F08's broker.
func host(_ c: LinuxContainer, _ shell: String, timeout: Int64 = 120) async throws -> Result {
    try await control(c, ["/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec", "client", shell], timeout: timeout)
}
func hypervisors(under root: String) -> [Int32] {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
    return entries.compactMap { Int32($0) }.filter { pid in
        guard let line = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return false }
        let words = line.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return words.first?.hasSuffix("cloud-hypervisor") == true && words.contains { $0.contains(root) }
    }
}

// MARK: the full profile on Cloud Hypervisor

/// F08BootExtension's changes, plus undoing containerization's read-only
/// initial filesystem on Cloud Hypervisor.
struct FullBoot: CHInstanceExtension {
    func configureCH(_ config: inout CloudHypervisor.VmConfig) throws {
        guard let index = config.disks?.firstIndex(where: { $0.id == "rootfs" }) else {
            struct NoRootDisk: Error {}
            throw NoRootDisk()
        }
        config.disks![index].readonly = false
        var tokens = (config.payload.cmdline ?? "").split(separator: " ").map(String.init)
        tokens.removeAll { $0 == "ro" || $0.hasPrefix("init=") }
        tokens += ["rw", "init=/sbin/init", "systemd.unified_cgroup_hierarchy=1",
                   "systemd.legacy_systemd_cgroup_controller=0"]
        config.payload.cmdline = tokens.joined(separator: " ")
        config.balloon = CloudHypervisor.BalloonConfig(size: 0, deflateOnOom: false)
        // Unprivileged, Cloud Hypervisor can open a TAP its user owns, but
        // setting its MTU needs CAP_NET_ADMIN (SIOCSIFMTU: EPERM, the VM does
        // not boot). The TAP is configured by whoever created it; the guest
        // side's MTU is still set by vminitd.
        for index in config.net?.indices ?? [].indices { config.net![index].mtu = nil }
    }
}
/// F08VMM: each container's first mount read-only, and FullBoot.
struct FullManager: VirtualMachineManager {
    let base: CHVirtualMachineManager
    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        for key in configuration.mountsByID.keys where !(configuration.mountsByID[key]!.isEmpty) {
            if !configuration.mountsByID[key]![0].options.contains("ro") {
                configuration.mountsByID[key]![0].options.append("ro")
            }
        }
        configuration.extensions.append(FullBoot())
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }
}

let kernelPath = argument("--kernel"), initfsPath = argument("--initfs"), fullRoot = argument("--full-root")
let controlRoot = argument("--control-root"), writableDir = argument("--control-writable-dir")
let chPath = argument("--ch"), runtimeRoot = argument("--runtime-root"), tap = argument("--tap")
let bootLogDir = argument("--boot-log-dir")
try FileManager.default.createDirectory(atPath: runtimeRoot, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
let manager = FullManager(base: try CHVirtualMachineManager(
    kernel: Kernel(path: URL(fileURLWithPath: kernelPath), platform: .linuxAmd),
    initialFilesystem: .block(format: "ext4", source: fullRoot, destination: "/"),
    chBinary: URL(fileURLWithPath: chPath),
    runtimeRoot: URL(fileURLWithPath: runtimeRoot)))
let memory: UInt64 = 2048.mib()

/// One boot of the full root, as F08Guest.start: a fresh writable layer each time.
func boot(_ id: String) async throws -> (LinuxContainer, Double) {
    let writable = "\(writableDir)/\(id).ext4"
    let container = try LinuxContainer(
        id,
        rootfs: .block(format: "ext4", source: controlRoot, destination: "/", options: ["ro"]),
        writableLayer: .block(format: "ext4", source: writable, destination: "/"),
        vmm: manager, vm: VMResources(cpus: 2, memoryInBytes: memory + VMResources.guestMemoryOverhead)
    ) { config in
        config.cpus = 2
        config.memoryInBytes = memory
        config.interfaces = [TAPInterface(
            tapName: tap, ipv4Address: try! CIDRv4("192.168.127.2/24"),
            ipv4Gateway: try! IPv4Address("192.168.127.1"), macAddress: try! MACAddress("5a:94:ef:e4:0c:ee"))]
        config.dns = DNS(nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:2"])
        config.process.arguments = ["/bin/sh", "-c", "trap 'exit 0' TERM INT; while :; do sleep 1; done"]
        config.process.capabilities = .allCapabilities
        config.mounts.append(.any(type: "none", source: "/mnt/koala-host/root", destination: "/host",
                                  options: ["rbind", "rw"]))
        config.maskedPaths = []
        config.readonlyPaths = []
        config.bootLog = .file(path: URL(fileURLWithPath: "\(bootLogDir)/\(id).log"), append: false)
    }
    let started = Date()
    try await container.create()
    try await container.start()
    return (container, Date().timeIntervalSince(started))
}
/// `systemctl is-system-running --wait`, with the failed units if not running.
func systemState(_ c: LinuxContainer) async throws -> (String, Double) {
    let started = Date()
    let state = try await host(c, "timeout 180 systemctl is-system-running --wait", timeout: 200).trimmed
    return (state, Date().timeIntervalSince(started))
}
func failedUnits(_ c: LinuxContainer) async -> String {
    (try? await host(c, "systemctl --failed --no-legend --plain | head -10").trimmed) ?? "?"
}

let alpine = "alpine@sha256:85fe1e81d6758c208f3e1eed4338a1997e19d4be002d4dd32d3100c9a8c010a0"  // F08's pin
let marker = UUID().uuidString

// MARK: first boot

let (first, bootSeconds) = try await boot("l02c3-first")
note(String(format: "boot to agent: %.1f s", bootSeconds))

// 1. Boot.
let pid1 = try await host(first, "cat /proc/1/comm").trimmed
let (state, stateSeconds) = try await systemState(first)
let rootOptions = try await host(first, "findmnt -no OPTIONS /").trimmed
note(String(format: "PID 1 %@, system %@ after %.1f s more, root %@", pid1, state, stateSeconds, rootOptions))
let firstFailed = state == "running" ? "" : await failedUnits(first)
check("systemd is PID 1, the system is running, and the root is writable",
      pid1 == "systemd" && state == "running" && rootOptions.split(separator: ",").first == "rw",
      "failed units: \(firstFailed)")

// 2. Engine.
let engine = try await host(first, "systemctl is-active containerd docker | tr '\\n' ' '; stat -fc %T /sys/fs/cgroup").trimmed
check("containerd and docker are active; cgroup v2", engine == "active active cgroup2fs", engine)

// 3. Network.
let network = try await host(first, """
    ip -4 -o addr show eth0 | awk '{print $4}'; getent hosts example.com | awk '{print $1; exit}'; \
    curl -sS -o /dev/null -w '%{http_code}' --max-time 20 https://example.com
    """)
note("network: \(network.out.split(separator: "\n").joined(separator: ", ")) \(network.err.trimmingCharacters(in: .whitespacesAndNewlines))")
let netLines = network.out.split(separator: "\n").map(String.init)
check("eth0 is 192.168.127.2/24, DNS resolves through 192.168.127.1, and HTTPS reaches the internet",
      netLines.count == 3 && netLines[0] == "192.168.127.2/24" && !netLines[1].isEmpty && netLines[2] == "200",
      network.out + network.err)

// 4. Pull.
let pullStart = Date()
let pull = try await host(first, "docker pull -q \(alpine) && docker image inspect -f '{{.Architecture}}' \(alpine)", timeout: 300)
note(String(format: "docker pull: %.1f s, %@", Date().timeIntervalSince(pullStart), pull.trimmed.replacingOccurrences(of: "\n", with: ", ")))
check("docker pull of F08's alpine digest gives an amd64 image", pull.status == 0 && pull.trimmed.hasSuffix("amd64"), pull.out + pull.err)

// 5. Run.
let runOut = try await host(first, "docker run --rm --network bridge \(alpine) sh -c 'uname -m; wget -qO- https://example.com | grep -c \"Example Domain\"'", timeout: 120)
check("docker run on the bridge network: x86_64, and the container reaches the internet",
      runOut.status == 0 && runOut.out.split(separator: "\n").first == "x86_64" && runOut.trimmed.hasSuffix("1") && runOut.trimmed != "x86_64",
      runOut.out + runOut.err)

// 6. Build.
let build = try await host(first, """
    set -e; d=$(mktemp -d); printf 'FROM \(alpine)\\nRUN echo built-in-guest > /built\\nCMD ["cat", "/built"]\\n' > $d/Dockerfile; \
    docker build -q -t koala-l02c3-built:v1 $d >/dev/null; docker run --rm koala-l02c3-built:v1
    """, timeout: 300)
check("docker build from the pinned digest, then run the built image", build.status == 0 && build.trimmed == "built-in-guest", build.out + build.err)

// 7. cgroup limits.
let limits = try await host(first, "docker run --rm --memory 64m --cpus 0.5 \(alpine) sh -c 'cat /sys/fs/cgroup/memory.max; cat /sys/fs/cgroup/cpu.max'", timeout: 120)
check("--memory 64m --cpus 0.5 give memory.max 67108864 and cpu.max 50000 100000",
      limits.out == "67108864\n50000 100000\n", limits.out + limits.err)

// 8. Published port.
let port = try await host(first, """
    docker run -d --name l02c3-web -p 18080:8080 \(alpine) sh -c 'while true; do printf "HTTP/1.0 200 OK\\r\\n\\r\\nok-from-container\\n" | nc -l -p 8080; done' >/dev/null; \
    for i in $(seq 1 50); do r=$(curl -s --max-time 2 http://127.0.0.1:18080/) && [ -n "$r" ] && break; sleep 0.2; done; echo "$r"; docker rm -f l02c3-web >/dev/null
    """, timeout: 120)
check("a port published with -p 18080:8080 answers on 127.0.0.1:18080", port.trimmed == "ok-from-container", port.out + port.err)

// 9. Balloon.
let instance = try await first.withVirtualMachineInstance { $0 as? CHVirtualMachineInstance }
if let vm = instance {
    func memTotal() async throws -> Int { Int(try await control(first, ["/bin/sh", "-c", "awk '/MemTotal/ {print $2}' /proc/meminfo"]).trimmed) ?? 0 }
    func settle(_ expected: UInt64) async throws -> UInt64 {
        var actual: UInt64 = 0
        for _ in 0..<150 {
            actual = try await vm.memoryActualSize() ?? 0
            if actual + 16.mib() >= expected && actual <= expected + 16.mib() { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        return actual
    }
    let full = try await vm.memoryActualSize() ?? 0, fullKiB = try await memTotal()
    try await vm.setBalloonSize(512.mib())
    let inflated = try await settle(full > 512.mib() ? full - 512.mib() : 0), inflatedKiB = try await memTotal()
    try await vm.setBalloonSize(0)
    let deflated = try await settle(full), deflatedKiB = try await memTotal()
    note("balloon: host \(full / 1_048_576) -> \(inflated / 1_048_576) -> \(deflated / 1_048_576) MiB; guest MemTotal \(fullKiB) -> \(inflatedKiB) -> \(deflatedKiB) KiB")
    check("the balloon takes 512 MiB from the full guest and gives it back (host and guest agree)",
          full > 512.mib() && inflated + 512.mib() + 16.mib() >= full && inflated + 512.mib() <= full + 16.mib()
            && deflated + 16.mib() >= full && fullKiB - inflatedKiB > 500 * 1024 && fullKiB - inflatedKiB < 540 * 1024
            && deflatedKiB + 16 * 1024 >= fullKiB)
} else {
    check("the balloon takes 512 MiB from the full guest and gives it back (host and guest agree)", false, "no Cloud Hypervisor instance")
}

// 10. Clean restart.
_ = try await host(first, "echo \(marker) > /var/lib/koala-sample/l02c3-marker && sync")
_ = try? await host(first, "systemctl poweroff", timeout: 10)
var stopped = false
for _ in 0..<600 {
    if (try? await first.withVirtualMachineInstance({ $0.state == .stopped })) ?? true { stopped = true; break }
    if hypervisors(under: runtimeRoot).isEmpty { stopped = true; break }
    try await Task.sleep(for: .milliseconds(100))
}
note("systemctl poweroff stopped the VM: \(stopped)")
try? await first.stop()
let (second, secondBoot) = try await boot("l02c3-second")
let (secondState, _) = try await systemState(second)
let kept = try await host(second, "cat /var/lib/koala-sample/l02c3-marker; docker image inspect -f ok \(alpine); docker image inspect -f ok koala-l02c3-built:v1")
note(String(format: "second boot: %.1f s to agent, system %@", secondBoot, secondState))
check("systemctl poweroff stops the VM; the next boot runs, with the marker and both images kept",
      stopped && secondState == "running" && kept.out == "\(marker)\nok\nok\n",
      "stopped \(stopped), state \(secondState), \(kept.out)\(kept.err)")

// 11. Forced restart.
let victims = hypervisors(under: runtimeRoot)
victims.forEach { _ = kill($0, SIGKILL) }
try await Task.sleep(for: .seconds(1))
try? await second.stop()
let (third, _) = try await boot("l02c3-third")
let (thirdState, _) = try await systemState(third)
let after = try await host(third, "cat /var/lib/koala-sample/l02c3-marker; docker run --rm \(alpine) echo engine-ok", timeout: 120)
let thirdFailed = thirdState == "running" ? "" : await failedUnits(third)
check("after the hypervisor is killed, the next boot runs, the marker is kept and docker run works",
      victims.count == 1 && thirdState == "running" && after.out == "\(marker)\nengine-ok\n",
      "victims \(victims), state \(thirdState) \(thirdFailed), \(after.out)\(after.err)")

// 12. Lifecycle.
try await third.stop()
try await Task.sleep(for: .milliseconds(500))
let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot)) ?? []
check("no cloud-hypervisor is left and the runtime root is empty",
      hypervisors(under: runtimeRoot).isEmpty && leftovers.isEmpty, "\(hypervisors(under: runtimeRoot)) \(leftovers)")

print("RESULT \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
