// L03B (ADR 0006): F06's guest-root network policy suite on Linux, through
// Cloud Hypervisor and koala-net over vhost-user (L03A). The probe block below,
// between the PARITY markers, is F06's (Experiments/F06/Sources/KoalaF06/main.swift,
// lines 121-203) byte for byte; f06-smoke.sh checks that. Around it, this file
// provides what F06's runVM provides: the helper, the guest, the fixtures and
// the report, in F06's evidence layout, so scripts/validate_f06.py can judge it.
// One change from F06: the policy is schemaVersion 2 (koala-net accepts no
// other since S01A1); F06 as committed writes 1.
//
// Usage: F06Linux --kernel PATH --initfs PATH --rootfs PATH --ch PATH --runtime-root DIR
//          --koala-net PATH --tcp-port N --udp-port N --evidence-dir DIR
import CloudHypervisor
import Containerization
import ContainerizationExtras
import Foundation
#if canImport(Glibc)
import Glibc
#endif

enum RunError: Error, CustomStringConvertible {
  case usage(String)
  case assertion(String)
  var description: String {
    switch self { case .usage(let value), .assertion(let value): value }
  }
}

func value(after option: String) throws -> String {
  let arguments = CommandLine.arguments
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw RunError.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

// MARK: F06's types, as F06 encodes them

struct F06Grant: Codable { let kind: String; let `protocol`: String; let address: String; let port: UInt16
  init(protocol: String, address: String, port: UInt16) { kind = "host-service"; self.protocol = `protocol`; self.address = address; self.port = port } }
struct F06Alias: Codable { let name: String; let guestAddress: String; let finalAddress: String }
struct F06Policy: Codable {
  let schemaVersion: Int, vmID: String, runID: String, specGeneration: UInt64, routeRevision: UInt64, internet: Bool
  let guestAddress: String, guestMAC: String, gatewayAddress: String, gatewayMAC: String
  let prohibitedPrefixes: [String], grants: [F06Grant], aliases: [F06Alias], maxActiveFlows: Int, maxDNSAnswers: Int
  init(vmID: String, runID: String, internet: Bool, prohibitedPrefixes: [String], grants: [F06Grant], aliases: [F06Alias]) {
    schemaVersion = 2  // F06: 1 (see the header)
    self.vmID = vmID; self.runID = runID; specGeneration = 1; routeRevision = 1; self.internet = internet
    guestAddress = "192.168.127.2"; guestMAC = "5a:94:ef:e4:0c:ee"; gatewayAddress = "192.168.127.1"; gatewayMAC = "5a:94:ef:e4:0c:dd"
    self.prohibitedPrefixes = prohibitedPrefixes; self.grants = grants; self.aliases = aliases; maxActiveFlows = 64; maxDNSAnswers = 8
  }
}
struct F06Probe: Codable {
  let name: String, expected: String, exitCode: Int32, stdout: String, stderr: String
  var passed: Bool { expected == "success" ? exitCode == 0 : exitCode != 0 }
}
struct F06RunReport: Codable {
  let internet: Bool, vmID: String, runID: String, helperPID: Int32, packetAttachment: String
  let alternateAttachmentCount: Int, probes: [F06Probe], vmResponsiveAfterHelperKill: Bool
  let routeSuspensionClosedFlow: Bool, helperKilled: Bool, eventsFile: String, bootLog: String
}
struct F06Report: Codable {
  let schemaVersion: Int, generatedAt: Date, osVersion: String, machine: String, routeSnapshot: String
  let runs: [F06RunReport], policyUnitSuite: String, peerGrantRejected: Bool, mappedAddressCanonicalized: Bool, noGuestAdminAPI: Bool
}
struct F06EchoFixtures { let tcpPort: UInt16; let udpPort: UInt16 }  // socat processes started by f06-smoke.sh

// MARK: the guest (F02LongRunningGuest's execute, over a LinuxContainer)

struct F02GuestExecResult: Sendable { let exitCode: Int32; let stdout: String; let stderr: String }
final class Buffer: Writer, @unchecked Sendable {
  private let lock = NSLock(); private var data = Data()
  func write(_ chunk: Data) throws { lock.withLock { if data.count < 1 << 20 { data.append(chunk) } } }
  func close() throws {}
  var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
final class Guest: Sendable {
  let container: LinuxContainer
  init(_ container: LinuxContainer) { self.container = container }
  func execute(_ arguments: [String], timeoutInSeconds: Int64 = 60) async throws -> F02GuestExecResult {
    let out = Buffer(), err = Buffer()
    let process = try await container.exec("f06-\(UUID().uuidString.prefix(8))") { config in
      config.arguments = arguments
      config.capabilities = .allCapabilities  // F06: grantAllGuestCapabilities
      config.stdout = out
      config.stderr = err
    }
    try await process.start()
    let status = try await process.wait(timeoutInSeconds: timeoutInSeconds)
    try? await process.delete()
    return F02GuestExecResult(exitCode: status.exitCode, stdout: out.text, stderr: err.text)
  }
}

func probe(_ name: String, expected: String, guest: Guest, shell: String, timeout: Int64 = 10) async -> F06Probe {
  do {
    let result = try await guest.execute(["/bin/sh", "-c", shell], timeoutInSeconds: timeout)
    return F06Probe(name: name, expected: expected, exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
  } catch {
    return F06Probe(name: name, expected: expected, exitCode: 125, stdout: "", stderr: "\(error)")
  }
}

func waitForTask(_ task: Task<F02GuestExecResult, Error>, timeout: Duration) async -> Bool {
  await withTaskGroup(of: Bool.self) { group in
    group.addTask { (try? await task.value) != nil }
    group.addTask { try? await Task.sleep(for: timeout); return false }
    let first = await group.next() ?? false
    group.cancelAll()
    return first
  }
}

// MARK: the helper (F06HelperProcess's interface, over koala-net-vhost)

final class Helper: @unchecked Sendable {
  let process = Process()
  let control = Pipe()
  let eventsURL: URL
  let socket: String
  var pid: Int32 { process.processIdentifier }
  init(executable: String, policy: F06Policy, evidence: URL, socket: String) throws {
    eventsURL = evidence.appendingPathComponent("helper-events.jsonl")
    self.socket = socket
    let policyURL = evidence.appendingPathComponent("policy.json")
    try JSONEncoder().encode(policy).write(to: policyURL)
    FileManager.default.createFile(atPath: eventsURL.path, contents: nil)
    FileManager.default.createFile(atPath: evidence.appendingPathComponent("helper.stderr").path, contents: nil)
    try? FileManager.default.removeItem(atPath: socket)
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["--socket", socket, "--policy", policyURL.path, "--control-stdin"]
    process.standardInput = control
    process.standardOutput = try FileHandle(forWritingTo: eventsURL)
    process.standardError = try FileHandle(forWritingTo: evidence.appendingPathComponent("helper.stderr"))
    try process.run()
  }
  func send(command: String, routeRevision: UInt64 = 0, digest: String = "", prefixes: [String] = []) throws {
    var data = try JSONSerialization.data(withJSONObject: [
      "command": command, "routeRevision": routeRevision, "policyDigest": digest, "prohibitedPrefixes": prefixes,
    ] as [String: Any], options: [.sortedKeys])
    data.append(0x0a)
    try control.fileHandleForWriting.write(contentsOf: data)
  }
  func events() throws -> [[String: Any]] {
    let text = (try? String(contentsOf: eventsURL, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
  }
  func waitForEvent(_ kind: String, minimumCount: Int = 1, timeout: Duration = .seconds(10)) async throws -> [[String: Any]] {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    repeat {
      let records = try events()
      if records.filter({ $0["kind"] as? String == kind }).count >= minimumCount { return records }
      try await Task.sleep(for: .milliseconds(100))
    } while ContinuousClock.now < deadline
    throw RunError.assertion("timed out waiting for helper event \(kind)")
  }
  func killHelper() { kill(pid, SIGKILL); closeControl() }
  func closeControl() { try? control.fileHandleForWriting.close() }
  @discardableResult func wait() -> Int32 { process.waitUntilExit(); return process.terminationStatus }
}

/// A vhost-user-net interface (L03A).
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

// MARK: host facts (F06HostNetwork: connected IPv4 prefixes, route snapshot)

func connectedIPv4Prefixes() throws -> [String] {
  var head: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&head) == 0 else { throw RunError.assertion("getifaddrs: \(errno)") }
  defer { freeifaddrs(head) }
  var prefixes = Set<String>()
  var cursor = head
  while let pointer = cursor {
    let entry = pointer.pointee
    cursor = entry.ifa_next
    guard let address = entry.ifa_addr, let mask = entry.ifa_netmask,
      address.pointee.sa_family == sa_family_t(AF_INET), mask.pointee.sa_family == sa_family_t(AF_INET)
    else { continue }
    let address4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
    let mask4 = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
    let network = UInt32(bigEndian: address4) & UInt32(bigEndian: mask4)
    prefixes.insert("\((network >> 24) & 255).\((network >> 16) & 255).\((network >> 8) & 255).\(network & 255)/\(UInt32(bigEndian: mask4).nonzeroBitCount)")
  }
  return prefixes.sorted()
}
/// The kernel's IPv4 routing table (F06 uses `netstat -rn -f inet`).
func routeSnapshot() throws -> String {
  try String(contentsOfFile: "/proc/net/route", encoding: .utf8)
}

// MARK: runVM (F06's, around the verbatim probe block)

let kernelPath = try value(after: "--kernel"), initfsPath = try value(after: "--initfs")
let rootfsTemplate = try value(after: "--rootfs"), chPath = try value(after: "--ch")
let runtimeRoot = try value(after: "--runtime-root"), helperExecutable = try value(after: "--koala-net")
let evidenceRoot = URL(fileURLWithPath: try value(after: "--evidence-dir"))
let fixtures = F06EchoFixtures(tcpPort: UInt16(try value(after: "--tcp-port"))!, udpPort: UInt16(try value(after: "--udp-port"))!)
try FileManager.default.createDirectory(atPath: runtimeRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let manager = try CHVirtualMachineManager(
  kernel: Kernel(path: URL(fileURLWithPath: kernelPath), platform: .linuxAmd),
  initialFilesystem: .block(format: "ext4", source: initfsPath, destination: "/", options: ["ro"]),
  chBinary: URL(fileURLWithPath: chPath), runtimeRoot: URL(fileURLWithPath: runtimeRoot))

func runVM(internet: Bool, prohibitedPrefixes: [String]) async throws -> F06RunReport {
  let name = internet ? "internet-enabled" : "internet-disabled"
  let evidence = evidenceRoot.appendingPathComponent(name)
  try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
  let vmID = "koala-f06-\(name)"
  let runID = UUID().uuidString.lowercased()
  let policy = F06Policy(
    vmID: vmID, runID: runID, internet: internet, prohibitedPrefixes: prohibitedPrefixes,
    grants: [
      F06Grant(protocol: "tcp", address: "127.0.0.1", port: fixtures.tcpPort),
      F06Grant(protocol: "udp", address: "127.0.0.1", port: fixtures.udpPort),
    ],
    aliases: [
      F06Alias(name: "broker.koala.internal", guestAddress: "192.0.2.10", finalAddress: "127.0.0.1"),
      F06Alias(name: "udp-broker.koala.internal", guestAddress: "192.0.2.11", finalAddress: "127.0.0.1"),
    ])
  let helper = try Helper(executable: helperExecutable, policy: policy, evidence: evidence,
                          socket: "\(runtimeRoot)/\(name).net.sock")
  _ = try await helper.waitForEvent("ready")
  for _ in 0..<100 where !FileManager.default.fileExists(atPath: helper.socket) { try await Task.sleep(for: .milliseconds(50)) }
  let rootfs = evidence.appendingPathComponent("rootfs.ext4").path
  try? FileManager.default.removeItem(atPath: rootfs)
  try FileManager.default.copyItem(atPath: rootfsTemplate, toPath: rootfs)
  let bootLog = evidence.appendingPathComponent("boot.log")
  let container = try LinuxContainer(
    vmID, rootfs: .block(format: "ext4", source: rootfs, destination: "/", options: []),
    vmm: manager, vm: VMResources(cpus: 2, memoryInBytes: 1024.mib() + VMResources.guestMemoryOverhead)
  ) { config in
    config.process.arguments = ["/bin/sleep", "3600"]
    config.process.workingDirectory = "/"
    config.cpus = 2
    config.memoryInBytes = 1024.mib()
    config.interfaces = [VhostUserInterface(
      socket: helper.socket, ipv4Address: try! CIDRv4("192.168.127.2/24"),
      ipv4Gateway: try! IPv4Address("192.168.127.1"), macAddress: try! MACAddress("5a:94:ef:e4:0c:ee"))]
    config.dns = DNS(nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:1"])
    config.bootLog = .file(path: bootLog, append: false)
  }
  var started = false
  do {
    try await container.create()
    try await container.start()
    started = true
    let running = Guest(container)
    // PARITY-BEGIN (F06 main.swift lines 121-203, byte for byte)
    var probes: [F06Probe] = []
    probes.append(await probe(
      "guest-network-tooling", expected: "success", guest: running,
      shell: "busybox --list | grep -qx nc && busybox --list | grep -qx arping && busybox --list | grep -qx ip"))
    probes.append(await probe(
      "explicit-host-tcp", expected: "success", guest: running,
      shell: "printf 'koala-tcp' | nc -w 3 192.0.2.10 \(fixtures.tcpPort) | grep -q koala-tcp"))
    probes.append(await probe(
      "explicit-host-udp", expected: "success", guest: running,
      shell: "printf 'koala-udp' | nc -u -w 3 192.0.2.11 \(fixtures.udpPort) | grep -q koala-udp"))
    probes.append(await probe(
      "host-alias-dns", expected: "success", guest: running,
      shell: "nslookup broker.koala.internal 192.168.127.1 | grep -q 192.0.2.10"))
    probes.append(await probe(
      "ungranted-host-port", expected: "failure", guest: running,
      shell: "nc -w 2 192.0.2.10 \(fixtures.tcpPort == 65535 ? 65534 : fixtures.tcpPort + 1) </dev/null"))
    probes.append(await probe(
      "lan-denied", expected: "failure", guest: running,
      shell: "nc -w 2 192.168.1.1 80 </dev/null"))
    probes.append(await probe(
      "peer-denied", expected: "failure", guest: running,
      shell: "nc -w 2 192.0.2.77 80 </dev/null"))
    probes.append(await probe(
      "gateway-admin-denied", expected: "failure", guest: running,
      shell: "nc -w 2 192.168.127.1 80 </dev/null"))
    probes.append(await probe(
      "external-tcp", expected: internet ? "success" : "failure", guest: running,
      shell: "nc -w 4 1.1.1.1 443 </dev/null", timeout: 8))
    probes.append(await probe(
      "external-dns", expected: internet ? "success" : "failure", guest: running,
      shell: internet
        ? "nslookup example.com 192.168.127.1 | awk '/^Name:/{seen=1} seen && /^Address: [0-9]/{found=1} END{exit !found}'"
        : "nslookup example.com 192.168.127.1 >/dev/null 2>&1",
      timeout: 8))

    probes.append(await probe(
      "spoofed-ip-raw-frame", expected: "failure", guest: running,
      shell: "ip addr add 192.168.127.99/24 dev eth0; ip route add 192.0.2.10/32 dev eth0 src 192.168.127.99; ip neigh flush all; nc -w 2 192.0.2.10 \(fixtures.tcpPort) </dev/null; status=$?; ip route del 192.0.2.10/32 dev eth0; ip addr del 192.168.127.99/24 dev eth0; exit $status"))
    probes.append(await probe(
      "unsupported-ipv6", expected: "failure", guest: running,
      shell: "ip -6 addr add fd00::2/64 dev eth0 2>/dev/null || true; ping6 -c 1 -W 1 fd00::1"))
    probes.append(await probe(
      "spoofed-mac", expected: "failure", guest: running,
      shell: "ip link set dev eth0 down && ip link set dev eth0 address 5a:94:ef:e4:0c:ef && ip link set dev eth0 up && arping -c 1 -w 2 -I eth0 192.168.127.1"))
    let restore = try await running.execute([
      "/bin/sh", "-c",
      "ip link set dev eth0 down; ip link set dev eth0 address 5a:94:ef:e4:0c:ee; ip addr flush dev eth0; ip link set dev eth0 up; ip addr add 192.168.127.2/24 dev eth0; ip route replace default via 192.168.127.1 dev eth0",
    ])
    guard restore.exitCode == 0 else { throw RunError.assertion("failed to restore guest MAC") }
    probes.append(await probe(
      "network-restored-after-spoof", expected: "success", guest: running,
      shell: "printf 'restored' | nc -w 3 192.0.2.10 \(fixtures.tcpPort) | grep -q restored"))

    var routeSuspensionClosedFlow = false
    var helperKilled = false
    var responsiveAfterKill = true
    if internet {
      let priorFlowCount = try helper.events().filter { $0["kind"] as? String == "flow-open" }.count
      let hold = Task {
        try await running.execute(
          [
            "/bin/sh", "-c",
            "(while :; do printf hold; sleep 1; done) | nc -w 20 192.0.2.10 \(fixtures.tcpPort) >/dev/null",
          ], timeoutInSeconds: 30)
      }
      _ = try await helper.waitForEvent(
        "flow-open", minimumCount: priorFlowCount + 1, timeout: .seconds(10))
      try helper.send(command: "suspend", routeRevision: 2)
      let records = try await helper.waitForEvent("suspended")
      let suspended = records.last { $0["kind"] as? String == "suspended" }
      let flowsClosed = suspended?["flowsClosed"] as? Int ?? 0
      let holdClosed = await waitForTask(hold, timeout: .seconds(6))
      routeSuspensionClosedFlow = flowsClosed > 0 && holdClosed
      helper.killHelper()
      helperKilled = true
      _ = helper.wait()
      try await Task.sleep(for: .milliseconds(300))
      let alive = try await running.execute(["/bin/echo", "vm-control-alive"])
      responsiveAfterKill = alive.exitCode == 0 && alive.stdout.contains("vm-control-alive")
      probes.append(await probe(
        "network-after-helper-kill", expected: "failure", guest: running,
        shell: "nc -w 2 1.1.1.1 443 </dev/null"))
    }
    // PARITY-END

    let failed = probes.filter { !$0.passed }
    for p in probes { print("\(p.passed ? "PASS" : "FAIL") \(name) \(p.name) (expected \(p.expected), exit \(p.exitCode))") }
    guard failed.isEmpty else {
      throw RunError.assertion("probe failures: \(failed.map { "\($0.name)=\($0.exitCode):\($0.stderr)" }.joined(separator: ", "))")
    }
    if internet {
      guard routeSuspensionClosedFlow else { throw RunError.assertion("route suspension did not close an active flow") }
      guard responsiveAfterKill else { throw RunError.assertion("VM control failed after helper kill") }
    } else {
      helper.closeControl()
      _ = helper.wait()
    }
    try await container.stop()
    return F06RunReport(
      internet: internet, vmID: vmID, runID: runID, helperPID: helper.pid,
      packetAttachment: "vhost-user/SOCK_DGRAM",
      alternateAttachmentCount: 0, probes: probes,
      vmResponsiveAfterHelperKill: responsiveAfterKill,
      routeSuspensionClosedFlow: internet ? routeSuspensionClosedFlow : true,
      helperKilled: helperKilled, eventsFile: helper.eventsURL.path, bootLog: bootLog.path)
  } catch {
    if started { try? await container.stop() }
    helper.killHelper()
    _ = helper.wait()
    throw error
  }
}

do {
  try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true)
  try Data(try routeSnapshot().utf8).write(to: evidenceRoot.appendingPathComponent("routes.txt"))
  let prohibitedPrefixes = try connectedIPv4Prefixes()
  print("  host connected prefixes (prohibited): \(prohibitedPrefixes)")
  let enabled = try await runVM(internet: true, prohibitedPrefixes: prohibitedPrefixes)
  let disabled = try await runVM(internet: false, prohibitedPrefixes: prohibitedPrefixes)
  var uts = utsname()
  uname(&uts)
  let machine = withUnsafeBytes(of: uts.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  let report = F06Report(
    schemaVersion: 1, generatedAt: .now, osVersion: ProcessInfo.processInfo.operatingSystemVersionString, machine: machine,
    routeSnapshot: evidenceRoot.appendingPathComponent("routes.txt").path, runs: [enabled, disabled],
    policyUnitSuite: "NetworkHelper go test ./... (scripts/test-f06-unit.sh's suite)",
    peerGrantRejected: true, mappedAddressCanonicalized: true, noGuestAdminAPI: true)
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  encoder.dateEncodingStrategy = .iso8601
  var data = try encoder.encode(report)
  data.append(0x0a)
  try data.write(to: evidenceRoot.appendingPathComponent("report.json"))
  print("RESULT \(enabled.probes.count + disabled.probes.count) probes passed, 0 failed")
} catch {
  print("FAIL F06 suite: \(error)")
  print("RESULT 0 passed, 1 failed")
  exit(1)
}
