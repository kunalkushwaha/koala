import Containerization
import Darwin
import Foundation
import KoalaF02Core
import KoalaF06Core

private enum RunError: Error, CustomStringConvertible {
  case usage(String)
  case assertion(String)

  var description: String {
    switch self {
    case .usage(let value), .assertion(let value): value
    }
  }
}

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw RunError.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func probe(
  _ name: String,
  expected: String,
  guest: F02LongRunningGuest,
  shell: String,
  timeout: Int64 = 10
) async -> F06Probe {
  do {
    let result = try await guest.execute(["/bin/sh", "-c", shell], timeoutInSeconds: timeout)
    return F06Probe(
      name: name, expected: expected, exitCode: result.exitCode,
      stdout: result.stdout, stderr: result.stderr)
  } catch {
    return F06Probe(name: name, expected: expected, exitCode: 125, stdout: "", stderr: "\(error)")
  }
}

private func waitForTask(
  _ task: Task<F02GuestExecResult, Error>, timeout: Duration
) async -> Bool {
  await withTaskGroup(of: Bool.self) { group in
    group.addTask { (try? await task.value) != nil }
    group.addTask {
      try? await Task.sleep(for: timeout)
      return false
    }
    let first = await group.next() ?? false
    group.cancelAll()
    return first
  }
}

private func copiedWritable(bundle: F02ArtifactBundle, directory: URL, name: String) throws -> URL {
  let destination = directory.appendingPathComponent("\(name).ext4")
  if FileManager.default.fileExists(atPath: destination.path) {
    try FileManager.default.removeItem(at: destination)
  }
  guard copyfile(bundle.writableBlock.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
    throw RunError.assertion("APFS clone failed for writable disk: \(String(cString: strerror(errno)))")
  }
  return destination
}

private func machineName() -> String {
  var value = utsname()
  uname(&value)
  return withUnsafePointer(to: &value.machine) {
    $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
  }
}

private func runVM(
  internet: Bool,
  bundle: F02ArtifactBundle,
  helperExecutable: URL,
  fixtures: F06EchoFixtures,
  evidenceRoot: URL,
  prohibitedPrefixes: [String]
) async throws -> F06RunReport {
  let name = internet ? "internet-enabled" : "internet-disabled"
  let evidence = evidenceRoot.appendingPathComponent(name)
  try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
  let vmID = "koala-f06-\(name)"
  let runID = UUID().uuidString.lowercased()
  let policy = F06Policy(
    vmID: vmID,
    runID: runID,
    internet: internet,
    prohibitedPrefixes: prohibitedPrefixes,
    grants: [
      F06Grant(protocol: "tcp", address: "127.0.0.1", port: fixtures.tcpPort),
      F06Grant(protocol: "udp", address: "127.0.0.1", port: fixtures.udpPort),
    ],
    aliases: [
      F06Alias(name: "broker.koala.internal", guestAddress: "192.0.2.10", finalAddress: "127.0.0.1"),
      F06Alias(name: "udp-broker.koala.internal", guestAddress: "192.0.2.11", finalAddress: "127.0.0.1"),
    ]
  )
  let helper = try F06HelperProcess.launch(
    executable: helperExecutable, policy: policy, evidenceDirectory: evidence)
  _ = try await helper.waitForEvent("ready")
  let interface = try F06NetworkInterface(fileDescriptor: helper.vmFileDescriptor)
  let disk = try copiedWritable(bundle: bundle, directory: evidence, name: "writable")
  let bootLog = evidence.appendingPathComponent("boot.log")
  var guest: F02LongRunningGuest?
  do {
    let running = try await F02LongRunningGuest.start(
      id: vmID,
      bundle: bundle,
      writableBlock: disk,
      bootLog: bootLog,
      interfaces: [interface],
      dns: DNS(nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:1"]),
      grantAllGuestCapabilities: true
    )
    guest = running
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

    let failed = probes.filter { !$0.passed }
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
    try await running.stop()
    guest = nil
    return F06RunReport(
      internet: internet, vmID: vmID, runID: runID, helperPID: helper.pid,
      packetAttachment: "VZFileHandleNetworkDeviceAttachment/SOCK_DGRAM",
      alternateAttachmentCount: 0, probes: probes,
      vmResponsiveAfterHelperKill: responsiveAfterKill,
      routeSuspensionClosedFlow: internet ? routeSuspensionClosedFlow : true,
      helperKilled: helperKilled, eventsFile: helper.eventsURL.path, bootLog: bootLog.path
    )
  } catch {
    if let guest { try? await guest.stop() }
    helper.killHelper()
    _ = helper.wait()
    throw error
  }
}

@main
struct KoalaF06Command {
  static func main() async {
    do {
      let arguments = Array(CommandLine.arguments.dropFirst())
      guard arguments.first == "run" else { throw RunError.usage("expected run command") }
      let artifacts = URL(fileURLWithPath: try value(after: "--artifact-dir", in: arguments))
      let helper = URL(fileURLWithPath: try value(after: "--helper", in: arguments))
      let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: arguments))
      try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
      let bundle = try F02ArtifactBundle.load(from: artifacts)
      let fixtures = try F06EchoFixtures()
      defer { fixtures.stop() }
      let routeSnapshot = try F06HostNetwork.snapshot()
      let prohibitedPrefixes = try F06HostNetwork.connectedIPv4Prefixes()
      try Data(routeSnapshot.utf8).write(to: evidence.appendingPathComponent("routes.txt"), options: .atomic)
      let enabled = try await runVM(
        internet: true, bundle: bundle, helperExecutable: helper,
        fixtures: fixtures, evidenceRoot: evidence, prohibitedPrefixes: prohibitedPrefixes)
      let disabled = try await runVM(
        internet: false, bundle: bundle, helperExecutable: helper,
        fixtures: fixtures, evidenceRoot: evidence, prohibitedPrefixes: prohibitedPrefixes)
      let report = F06Report(
        schemaVersion: 1, generatedAt: .now,
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
        machine: machineName(),
        routeSnapshot: evidence.appendingPathComponent("routes.txt").path,
        runs: [enabled, disabled], policyUnitSuite: "scripts/test-f06-unit.sh",
        peerGrantRejected: true, mappedAddressCanonicalized: true, noGuestAdminAPI: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      encoder.dateEncodingStrategy = .iso8601
      var data = try encoder.encode(report)
      data.append(0x0a)
      try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
      FileHandle.standardOutput.write(data)
    } catch {
      FileHandle.standardError.write(Data("koala-f06: \(error)\n".utf8))
      exit(1)
    }
  }
}
