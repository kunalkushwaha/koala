// L03A (ADR 0006 option A): guest frames reach koala-net's unchanged policy
// session through vhost-user. Cloud Hypervisor and koala-net-vhost both run as
// this user with no capabilities; there is no TAP and no /dev/net/tun. Prints
// one PASS/FAIL line per check and a RESULT line. Feasibility only.
//
// Usage: NetHarness --kernel PATH --initfs PATH --rootfs PATH --ch PATH --runtime-root DIR
//          --koala-net PATH --policy-allow FILE --policy-deny FILE --events-dir DIR
import CloudHypervisor
import Containerization
import ContainerizationExtras
import Foundation
#if canImport(Glibc)
import Glibc
#endif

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
        print("usage: NetHarness --kernel PATH --initfs PATH --rootfs PATH --ch PATH --runtime-root DIR "
              + "--koala-net PATH --policy-allow FILE --policy-deny FILE --events-dir DIR")
        exit(2)
    }
    return values[index + 1]
}

final class Buffer: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func write(_ chunk: Data) throws { lock.withLock { if data.count < 1 << 20 { data.append(chunk) } } }
    func close() throws {}
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
struct Result { let status: Int32; let out: String; let err: String; let seconds: Double
    var trimmed: String { out.trimmingCharacters(in: .whitespacesAndNewlines) } }

func sh(_ c: LinuxContainer, _ script: String, timeout: Int64 = 120) async throws -> Result {
    let out = Buffer(), err = Buffer()
    let process = try await c.exec("x-\(UUID().uuidString.prefix(8))") { config in
        config.arguments = ["/bin/sh", "-c", script]
        config.capabilities = .allCapabilities
        config.stdout = out
        config.stderr = err
    }
    let started = Date()
    try await process.start()
    let status = try await process.wait(timeoutInSeconds: timeout)
    try? await process.delete()
    return Result(status: status.exitCode, out: out.text, err: err.text, seconds: Date().timeIntervalSince(started))
}

/// The process's effective capabilities and real UID, from /proc.
func identity(_ pid: Int32) -> (uid: String, capEff: String) {
    let status = (try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)) ?? ""
    func field(_ name: String) -> String {
        status.split(separator: "\n").first { $0.hasPrefix(name) }.map {
            String($0.dropFirst(name.count).trimmingCharacters(in: .whitespaces).split(separator: "\t").first ?? "?")
        } ?? "?"
    }
    return (field("Uid:"), field("CapEff:"))
}
func processes(named suffix: String, under root: String) -> [Int32] {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
    return entries.compactMap { Int32($0) }.filter { pid in
        guard let line = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return false }
        let words = line.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return words.first?.hasSuffix(suffix) == true && words.contains { $0.contains(root) }
    }
}

/// A vhost-user-net interface (fork 4a9b361): Cloud Hypervisor connects to
/// koala-net's socket; the guest side is configured by vminitd as for a TAP.
struct VhostUserInterface: CHInterface, Interface, Sendable {
    let socket: String
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address?
    let macAddress: MACAddress?
    let mtu: UInt32 = 1500
    func chNetConfig() throws -> CloudHypervisor.NetConfig {
        CloudHypervisor.NetConfig(mac: macAddress?.description, vhostUser: true, vhostSocket: socket, vhostMode: .client)
    }
}

let kernelPath = argument("--kernel"), initfsPath = argument("--initfs"), rootfsPath = argument("--rootfs")
let chPath = argument("--ch"), runtimeRoot = argument("--runtime-root"), koalaNet = argument("--koala-net")
let allowPolicy = argument("--policy-allow"), denyPolicy = argument("--policy-deny"), eventsDir = argument("--events-dir")
try FileManager.default.createDirectory(atPath: runtimeRoot, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
let manager = try CHVirtualMachineManager(
    kernel: Kernel(path: URL(fileURLWithPath: kernelPath), platform: .linuxAmd),
    initialFilesystem: .block(format: "ext4", source: initfsPath, destination: "/", options: ["ro"]),
    chBinary: URL(fileURLWithPath: chPath),
    runtimeRoot: URL(fileURLWithPath: runtimeRoot))

/// koala-net-vhost for one VM, listening before the VM is created.
func startKoalaNet(_ name: String, policy: String) throws -> (Process, String) {
    let socket = "\(runtimeRoot)/\(name).net.sock"
    try? FileManager.default.removeItem(atPath: socket)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: koalaNet)
    process.arguments = ["--socket", socket, "--policy", policy]
    FileManager.default.createFile(atPath: "\(eventsDir)/\(name).events", contents: nil)
    FileManager.default.createFile(atPath: "\(eventsDir)/\(name).stderr", contents: nil)
    process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: "\(eventsDir)/\(name).events"))
    process.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: "\(eventsDir)/\(name).stderr"))
    try process.run()
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket) { usleep(50_000) }
    return (process, socket)
}
func boot(_ id: String, socket: String) async throws -> LinuxContainer {
    let container = try LinuxContainer(
        id, rootfs: .block(format: "ext4", source: rootfsPath, destination: "/", options: []),
        vmm: manager, vm: VMResources(cpus: 2, memoryInBytes: 1024.mib() + VMResources.guestMemoryOverhead)
    ) { config in
        config.process.arguments = ["/bin/sleep", "3600"]
        config.process.workingDirectory = "/"
        config.cpus = 2
        config.memoryInBytes = 1024.mib()
        config.interfaces = [VhostUserInterface(
            socket: socket, ipv4Address: try! CIDRv4("192.168.127.2/24"),
            ipv4Gateway: try! IPv4Address("192.168.127.1"), macAddress: try! MACAddress("5a:94:ef:e4:0c:ee"))]
        config.dns = DNS(nameservers: ["192.168.127.1"], options: ["timeout:2", "attempts:1"])
    }
    try await container.create()
    try await container.start()
    return container
}

// Guest probes. The granted host service is an echo server on the runner's
// loopback, reached at the alias 192.168.127.250:5201.
let probes = """
    echo "dns=$(nslookup example.com 192.168.127.1 >/dev/null 2>&1 && echo ok || echo fail)"
    echo "https=$(wget -q -T 8 -O /dev/null https://example.com && echo ok || echo fail)"
    echo "grant=$(echo ping-through-grant | nc -w 3 192.168.127.250 5201 2>/dev/null)"
    echo "ungranted=$(echo x | nc -w 3 192.168.127.250 5202 2>/dev/null || true)"
    echo "lan=$(nc -w 3 192.168.0.1 80 </dev/null >/dev/null 2>&1 && echo connected || echo fail)"
    echo "prohibited=$(nc -w 3 10.0.0.1 80 </dev/null >/dev/null 2>&1 && echo connected || echo fail)"
    """
func parse(_ out: String) -> [String: String] {
    Dictionary(out.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : (parts.count == 1 ? (parts[0], "") : nil)
    }, uniquingKeysWith: { a, _ in a })
}

// 6 (first, so it covers everything below). No privilege in this run.
let selfIdentity = identity(getpid())
check("no privilege: this process is uid \(getuid()) with CapEff 0, and there is no /dev/net/tun",
      getuid() != 0 && selfIdentity.capEff == "0000000000000000" && !FileManager.default.fileExists(atPath: "/dev/net/tun"),
      "uid \(getuid()) CapEff \(selfIdentity.capEff) tun \(FileManager.default.fileExists(atPath: "/dev/net/tun"))")

// MARK: allow policy

let (allowNet, allowSocket) = try startKoalaNet("allow", policy: allowPolicy)
let allowed = try await boot("l03a-allow", socket: allowSocket)
let chPIDs = processes(named: "cloud-hypervisor", under: runtimeRoot)
let identities = ([allowNet.processIdentifier] + chPIDs).map { identity($0) }
note("processes: koala-net-vhost \(allowNet.processIdentifier), cloud-hypervisor \(chPIDs): \(identities.map { "uid \($0.uid) CapEff \($0.capEff)" })")
check("koala-net-vhost and cloud-hypervisor run as uid \(getuid()) with no capabilities",
      chPIDs.count == 1 && identities.allSatisfy { $0.uid == String(getuid()) && $0.capEff == "0000000000000000" })

// 1. Attachment.
let link = try await sh(allowed, "ip -4 -o addr show eth0 | awk '{print $4}'; cat /sys/class/net/eth0/address")
check("the guest's eth0 is up at 192.168.127.2/24 with the Koala MAC, over vhost-user",
      link.trimmed == "192.168.127.2/24\n5a:94:ef:e4:0c:ee", link.out + link.err)

// 2-3. Policy, allow.
let allow = parse(try await sh(allowed, probes).out)
note("allow policy: \(allow.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
check("allow policy: DNS, HTTPS and the granted host service work",
      allow["dns"] == "ok" && allow["https"] == "ok" && allow["grant"] == "ping-through-grant", "\(allow)")
check("allow policy: an ungranted host port, a LAN address and a prohibited prefix are refused",
      allow["ungranted"] == "" && allow["lan"] == "fail" && allow["prohibited"] == "fail", "\(allow)")

// 7. Performance: request latency and bulk echo through the granted service; gateway ping.
let latency = try await sh(allowed, "for i in $(seq 1 200); do echo r | nc -w 2 192.168.127.250 5201 >/dev/null; done", timeout: 300)
let bulkBytes = 64 << 20
let bulk = try await sh(allowed, """
    head -c \(bulkBytes) /dev/zero > /tmp/bulk; s=$(cut -d' ' -f1 /proc/uptime)
    nc -w 5 192.168.127.250 5201 < /tmp/bulk | wc -c; e=$(cut -d' ' -f1 /proc/uptime); echo "$s $e"
    """, timeout: 300)
let bulkLines = bulk.out.split(separator: "\n").map(String.init)
let echoed = Int(bulkLines.first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
let times = bulkLines.count > 1 ? bulkLines[1].split(separator: " ").compactMap { Double($0) } : []
let bulkSeconds = times.count == 2 ? times[1] - times[0] : 0
let mbps = bulkSeconds > 0 ? Double(echoed) * 8 / bulkSeconds / 1_000_000 : 0
// F07's exact workloads and formulas (Experiments/F07/Sources/KoalaF07/main.swift):
// 12 sequential `printf x | nc` requests, and a 2 MiB echo counted one way,
// each timed from the host around the exec.
let f07Latency = try await sh(allowed, "i=0; while [ $i -lt 12 ]; do test \"$(printf x | nc -w 3 192.168.127.250 5201)\" = x || exit 1; i=$((i+1)); done", timeout: 60)
let f07Bulk = try await sh(allowed, "dd if=/dev/zero bs=65536 count=32 2>/dev/null | nc -w 10 192.168.127.250 5201 | wc -c | grep -q 2097152", timeout: 30)
let f07Mbps = Double(2 << 20) * 8 / f07Bulk.seconds / 1_000_000
let ping = try await sh(allowed, "ping -c 20 -i 0.2 -W 1 192.168.127.1 | tail -2", timeout: 60)
note(String(format: "F07 workload, 1 session: latency %.3f ms per request, throughput %.1f Mbit/s (F07 on VZ, 32 sessions: 3.354 ms, 461.70 Mbit/s)",
            f07Latency.seconds * 1000 / 12, f07Mbps))
note(String(format: "200 sequential requests: %.3f ms each (connect + echo, busybox nc, timed around the exec)", latency.seconds * 1000 / 200))
note(String(format: "64 MiB echo: %d of %d bytes back in %.2f s (guest clock) = %.1f Mbit/s one way", echoed, bulkBytes, bulkSeconds, mbps))
note("gateway ping: \(ping.trimmed.replacingOccurrences(of: "\n", with: "; "))")
check("performance measured: the request loop succeeds and 64 MiB echoes back intact",
      latency.status == 0 && f07Latency.status == 0 && f07Bulk.status == 0 && echoed == bulkBytes && bulkSeconds > 0,
      bulk.out + bulk.err + f07Latency.err + f07Bulk.err)

// 4. Guest-root spoofing: a forged source address, then a forged MAC.
let spoofIP = try await sh(allowed, """
    ip addr flush dev eth0; ip addr add 192.168.127.99/24 dev eth0; ip route add default via 192.168.127.1
    echo "grant=$(echo spoofed | nc -w 3 192.168.127.250 5201 2>/dev/null)"
    echo "dns=$(nslookup example.com 192.168.127.1 >/dev/null 2>&1 && echo ok || echo fail)"
    ip addr flush dev eth0; ip addr add 192.168.127.2/24 dev eth0; ip route add default via 192.168.127.1
    ip link set eth0 down; ip link set eth0 address 02:00:00:00:00:99; ip link set eth0 up; ip route add default via 192.168.127.1
    echo "mac_grant=$(echo spoofed | nc -w 3 192.168.127.250 5201 2>/dev/null)"
    ip link set eth0 down; ip link set eth0 address 5a:94:ef:e4:0c:ee; ip link set eth0 up; ip route add default via 192.168.127.1
    echo "restored=$(echo back | nc -w 3 192.168.127.250 5201 2>/dev/null)"
    """, timeout: 120)
let spoof = parse(spoofIP.out)
note("spoofing: \(spoof.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
check("a forged source IP or MAC gets nothing through; the real identity works again",
      spoof["grant"] == "" && spoof["dns"] == "fail" && spoof["mac_grant"] == "" && spoof["restored"] == "back", spoofIP.out + spoofIP.err)

// 5a. Kill koala-net: the VM keeps running, with no connectivity at all.
kill(allowNet.processIdentifier, SIGKILL)
allowNet.waitUntilExit()
let afterKill = parse(try await sh(allowed, probes).out)
let stillAlive = try await sh(allowed, "echo alive")
note("after koala-net is killed: \(afterKill.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
check("killing koala-net leaves the VM running with no connectivity (nothing allowed, nothing to the host)",
      stillAlive.trimmed == "alive" && afterKill["dns"] == "fail" && afterKill["https"] == "fail"
        && afterKill["grant"] == "" && afterKill["lan"] == "fail" && afterKill["prohibited"] == "fail", "\(afterKill)")
try await allowed.stop()

// MARK: deny policy

let (denyNet, denySocket) = try startKoalaNet("deny", policy: denyPolicy)
let denied = try await boot("l03a-deny", socket: denySocket)
let deny = parse(try await sh(denied, probes).out)
note("deny policy: \(deny.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
check("deny policy (no internet, no grants): DNS, HTTPS, the host service, LAN and prohibited all fail",
      deny["dns"] == "fail" && deny["https"] == "fail" && deny["grant"] == "" && deny["lan"] == "fail" && deny["prohibited"] == "fail",
      "\(deny)")

// 5b. Kill the hypervisor: the backend ends by itself.
for pid in processes(named: "cloud-hypervisor", under: runtimeRoot) { kill(pid, SIGKILL) }
var ended = false
for _ in 0..<100 { if !denyNet.isRunning { ended = true; break }; usleep(50_000) }
let denyErr = (try? String(contentsOfFile: "\(eventsDir)/deny.stderr", encoding: .utf8)) ?? ""
note("koala-net-vhost after the hypervisor is killed: \(denyErr.split(separator: "\n").last { $0.contains("device ended") }.map(String.init) ?? "(no device-ended line)")")
check("killing the hypervisor ends koala-net-vhost's device and session by itself", ended, denyErr)
if denyNet.isRunning { kill(denyNet.processIdentifier, SIGKILL) }
try? await denied.stop()

let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot))?.filter { !$0.hasSuffix(".sock") } ?? []
check("no cloud-hypervisor is left and the runtime root holds no VM",
      processes(named: "cloud-hypervisor", under: runtimeRoot).isEmpty && leftovers.isEmpty, "\(leftovers)")

print("RESULT \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
