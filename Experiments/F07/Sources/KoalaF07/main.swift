import Containerization
import Darwin
import Foundation
import KoalaF02Core
import KoalaF06Core
import KoalaF07Core

private enum F07RunError: Error, CustomStringConvertible {
  case usage(String)
  case assertion(String)

  var description: String {
    switch self { case .usage(let value), .assertion(let value): value }
  }
}

private let guestMemoryBytes: UInt64 = 256 << 20
private let perGuestAdmissionBytes: UInt64 = 320 << 20
private let hostReserveBytes: UInt64 = 4 << 30
private let requestedSizes = [1, 4, 8, 16, 32]
private let flowLimit = 8
private let latencyIterations = 12
private let throughputBytes = 2 << 20

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F07RunError.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func machineName() -> String {
  var value = utsname()
  uname(&value)
  return withUnsafePointer(to: &value.machine) {
    $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
  }
}

private func milliseconds(since start: Date) -> Double {
  Date().timeIntervalSince(start) * 1_000
}

private func cloneDisk(bundle: F02ArtifactBundle, to destination: URL) throws {
  if FileManager.default.fileExists(atPath: destination.path) {
    try FileManager.default.removeItem(at: destination)
  }
  guard copyfile(
    bundle.writableBlock.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0
  else {
    throw F07RunError.assertion("APFS disk clone failed: \(String(cString: strerror(errno)))")
  }
}

private final class F07Placement: @unchecked Sendable {
  let layout: F07Layout
  let policies: [F06Policy]
  let vmFileDescriptors: [Int32]
  private(set) var closed = Set<Int>()
  private let dedicated: [F06HelperProcess]
  private let shared: F07SharedHelperProcess?

  var helperPIDs: [Int32] {
    if let shared { return [shared.pid] }
    return dedicated.map(\.pid)
  }

  private init(
    layout: F07Layout, policies: [F06Policy], vmFileDescriptors: [Int32],
    dedicated: [F06HelperProcess], shared: F07SharedHelperProcess?
  ) {
    self.layout = layout
    self.policies = policies
    self.vmFileDescriptors = vmFileDescriptors
    self.dedicated = dedicated
    self.shared = shared
  }

  static func launch(
    layout: F07Layout, policies: [F06Policy], dedicatedExecutable: URL,
    sharedExecutable: URL, evidence: URL
  ) async throws -> F07Placement {
    switch layout {
    case .dedicated:
      var helpers: [F06HelperProcess] = []
      do {
        for (index, policy) in policies.enumerated() {
          let directory = evidence.appendingPathComponent("helper-\(index)")
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          let helper = try F06HelperProcess.launch(
            executable: dedicatedExecutable, policy: policy, evidenceDirectory: directory)
          _ = try await helper.waitForEvent("ready")
          helpers.append(helper)
        }
        return F07Placement(
          layout: layout, policies: policies,
          vmFileDescriptors: helpers.map(\.vmFileDescriptor), dedicated: helpers,
          shared: nil)
      } catch {
        for helper in helpers { helper.killHelper(); _ = helper.wait() }
        throw error
      }
    case .shared:
      let helper = try F07SharedHelperProcess.launch(
        executable: sharedExecutable, policies: policies, evidenceDirectory: evidence)
      do {
        try await helper.waitForReady(count: policies.count)
        return F07Placement(
          layout: layout, policies: policies,
          vmFileDescriptors: helper.vmFileDescriptors, dedicated: [], shared: helper)
      } catch {
        helper.killHelper(); _ = helper.wait()
        throw error
      }
    }
  }

  func events(for index: Int) throws -> [[String: Any]] {
    if let shared {
      return try shared.events().filter {
        ($0["sessionID"] as? String) == policies[index].runID
      }
    }
    return try dedicated[index].events()
  }

  func allEvents() throws -> [[String: Any]] {
    if let shared { return try shared.events() }
    return try dedicated.flatMap { try $0.events() }
  }

  func closeSession(_ index: Int) throws {
    guard !closed.contains(index) else { return }
    if let shared {
      try shared.send(sessionID: policies[index].runID, command: "close")
    } else {
      dedicated[index].closeControl()
      _ = dedicated[index].wait()
    }
    closed.insert(index)
  }

  func killForCrash(at index: Int) {
    if let shared {
      shared.killHelper()
      _ = shared.wait()
      for candidate in policies.indices { closed.insert(candidate) }
    } else if !closed.contains(index) {
      dedicated[index].killHelper()
      _ = dedicated[index].wait()
      closed.insert(index)
    }
  }

  func closeAll() {
    if let shared {
      if !F07ProcessMetrics.alive([shared.pid]) { return }
      for index in policies.indices where !closed.contains(index) {
        try? shared.send(sessionID: policies[index].runID, command: "close")
        closed.insert(index)
      }
      shared.closeControl()
      _ = shared.wait()
    } else {
      for index in dedicated.indices where !closed.contains(index) {
        dedicated[index].closeControl()
        _ = dedicated[index].wait()
        closed.insert(index)
      }
    }
  }
}

private func makePolicies(
  count: Int, prefix: String, fixtures: F06EchoFixtures, prohibited: [String]
) -> [F06Policy] {
  (0..<count).map { index in
    F06Policy(
      vmID: "\(prefix)-vm-\(index)", runID: UUID().uuidString.lowercased(),
      internet: false, prohibitedPrefixes: prohibited,
      grants: [F06Grant(protocol: "tcp", address: "127.0.0.1", port: fixtures.tcpPort)],
      aliases: [
        F06Alias(
          name: "echo.koala.internal", guestAddress: "192.0.2.10",
          finalAddress: "127.0.0.1")
      ], maxActiveFlows: flowLimit, maxDNSAnswers: 4)
  }
}

private func startGuests(
  policies: [F06Policy], placement: F07Placement, bundle: F02ArtifactBundle,
  evidence: URL
) async throws -> [F02LongRunningGuest] {
  var guests: [F02LongRunningGuest] = []
  do {
    for index in policies.indices {
      let directory = evidence.appendingPathComponent("vm-\(index)")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let disk = directory.appendingPathComponent("writable.ext4")
      try cloneDisk(bundle: bundle, to: disk)
      let interface = try F06NetworkInterface(
        fileDescriptor: placement.vmFileDescriptors[index])
      let guest = try await F02LongRunningGuest.start(
        id: policies[index].vmID, bundle: bundle, writableBlock: disk,
        bootLog: directory.appendingPathComponent("boot.log"),
        memoryInBytes: guestMemoryBytes, interfaces: [interface], dns: nil,
        grantAllGuestCapabilities: true)
      guests.append(guest)
    }
    return guests
  } catch {
    for guest in guests { try? await guest.stop() }
    throw error
  }
}

private func echoProbe(
  _ guest: F02LongRunningGuest, port: UInt16, expectedSuccess: Bool = true
) async -> Bool {
  do {
    let result = try await guest.execute(
      [
        "/bin/sh", "-c",
        "printf koala | nc -w 2 192.0.2.10 \(port) | grep -q koala",
      ], timeoutInSeconds: 6)
    return expectedSuccess ? result.exitCode == 0 : result.exitCode != 0
  } catch {
    return !expectedSuccess
  }
}

private func frameworkCount(baseline: Set<Int32>) throws -> Int {
  try F07ProcessMetrics.inventory().filter { identity in
    guard !baseline.contains(identity.pid) else { return false }
    let lower = identity.path.lowercased()
    return lower.contains("virtualization") || lower.contains("virtualmachine")
  }.count
}

private func runSample(
  layout: F07Layout, count: Int, repetition: Int, bundle: F02ArtifactBundle,
  dedicatedExecutable: URL, sharedExecutable: URL, fixtures: F06EchoFixtures,
  prohibited: [String], evidence: URL, baselinePIDs: Set<Int32>
) async throws -> F07Sample {
  let physical = ProcessInfo.processInfo.physicalMemory
  guard UInt64(count) * perGuestAdmissionBytes + hostReserveBytes <= physical else {
    return F07Sample(
      layout: layout, sessionCount: count, repetition: repetition,
      skippedReason:
        "conservative admission requires \(UInt64(count) * perGuestAdmissionBytes + hostReserveBytes) bytes, host reports \(physical)")
  }
  try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
  let policies = makePolicies(
    count: count, prefix: "f07-\(layout.rawValue)-\(count)-\(repetition)",
    fixtures: fixtures, prohibited: prohibited)
  let start = Date()
  let placement = try await F07Placement.launch(
    layout: layout, policies: policies, dedicatedExecutable: dedicatedExecutable,
    sharedExecutable: sharedExecutable, evidence: evidence)
  var guests: [F02LongRunningGuest] = []
  do {
    guests = try await startGuests(
      policies: policies, placement: placement, bundle: bundle, evidence: evidence)
    let startup = milliseconds(since: start)
    try await Task.sleep(for: .seconds(1))
    let helperPIDs = Set(placement.helperPIDs)
    let idle = try F07ProcessMetrics.sample(
      helperPIDs: helperPIDs, baselinePIDs: baselinePIDs, phase: "idle")

    let latencyStart = Date()
    for guest in guests {
      let command =
        "i=0; while [ $i -lt \(latencyIterations) ]; do "
        + "test \"$(printf x | nc -w 3 192.0.2.10 \(fixtures.tcpPort))\" = x || exit 1; "
        + "i=$((i+1)); done"
      let result = try await guest.execute(
        ["/bin/sh", "-c", command], timeoutInSeconds: Int64(latencyIterations * 5))
      guard result.exitCode == 0 else {
        throw F07RunError.assertion("latency workload failed: \(result.stderr)")
      }
    }
    let latency = milliseconds(since: latencyStart) / Double(count * latencyIterations)

    let throughputStart = Date()
    for guest in guests {
      let result = try await guest.execute(
        [
          "/bin/sh", "-c",
          "dd if=/dev/zero bs=65536 count=32 2>/dev/null | nc -w 10 192.0.2.10 \(fixtures.tcpPort) | wc -c | grep -q \(throughputBytes)",
        ], timeoutInSeconds: 30)
      guard result.exitCode == 0 else {
        throw F07RunError.assertion("throughput workload failed: \(result.stderr)")
      }
    }
    let throughputSeconds = Date().timeIntervalSince(throughputStart)
    let throughput = Double(count * throughputBytes * 8) / throughputSeconds / 1_000_000

    let activeTasks = guests.map { guest in
      Task {
        try await guest.execute(
          [
            "/bin/sh", "-c",
            "timeout 3 sh -c 'while :; do printf 0123456789abcdef; sleep 0.02; done' | nc -w 5 192.0.2.10 \(fixtures.tcpPort) >/dev/null",
          ], timeoutInSeconds: 8)
      }
    }
    try await Task.sleep(for: .milliseconds(600))
    let active = try F07ProcessMetrics.sample(
      helperPIDs: helperPIDs, baselinePIDs: baselinePIDs, phase: "active")
    for task in activeTasks { _ = try? await task.value }

    let teardownStart = Date()
    for guest in guests { try await guest.stop() }
    guests.removeAll()
    placement.closeAll()
    let teardown = milliseconds(since: teardownStart)
    var frameworkBaseline = false
    for _ in 0..<50 {
      if try frameworkCount(baseline: baselinePIDs) == 0 {
        frameworkBaseline = true
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    return F07Sample(
      layout: layout, sessionCount: count, repetition: repetition,
      startupMilliseconds: startup, teardownMilliseconds: teardown,
      latencyMillisecondsPerRequest: latency,
      throughputMegabitsPerSecond: throughput, idle: idle, active: active,
      helperPIDs: placement.helperPIDs,
      helpersReaped: !F07ProcessMetrics.alive(placement.helperPIDs),
      frameworkReturnedToBaseline: frameworkBaseline)
  } catch {
    for guest in guests { try? await guest.stop() }
    placement.closeAll()
    throw error
  }
}

private func runContainment(
  layout: F07Layout, bundle: F02ArtifactBundle, dedicatedExecutable: URL,
  sharedExecutable: URL, fixtures: F06EchoFixtures, prohibited: [String],
  evidence: URL
) async throws -> F07Containment {
  let count = 4
  try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
  let policies = makePolicies(
    count: count, prefix: "f07-containment-\(layout.rawValue)", fixtures: fixtures,
    prohibited: prohibited)
  let placement = try await F07Placement.launch(
    layout: layout, policies: policies, dedicatedExecutable: dedicatedExecutable,
    sharedExecutable: sharedExecutable, evidence: evidence)
  var guests: [F02LongRunningGuest] = []
  do {
    guests = try await startGuests(
      policies: policies, placement: placement, bundle: bundle, evidence: evidence)
    let malformed = try await guests[0].execute(
      [
        "/bin/sh", "-c",
        "ip link set eth0 down; ip link set eth0 address 5a:94:ef:e4:0c:ef; ip link set eth0 up; arping -c 1 -w 2 -I eth0 192.168.127.1",
      ], timeoutInSeconds: 8)
    let otherAfterMalformed = await echoProbe(guests[1], port: fixtures.tcpPort)
    let restore = try await guests[0].execute(
      [
        "/bin/sh", "-c",
        "ip link set eth0 down; ip link set eth0 address 5a:94:ef:e4:0c:ee; ip addr flush dev eth0; ip link set eth0 up; ip addr add 192.168.127.2/24 dev eth0; ip route replace default via 192.168.127.1 dev eth0",
      ])
    guard restore.exitCode == 0 else { throw F07RunError.assertion("MAC restore failed") }
    let malformedContained = malformed.exitCode != 0 && otherAfterMalformed

    let quotaVictim = guests[0]
    let overload = Task {
      try await quotaVictim.execute(
        [
          "/bin/sh", "-c",
          "i=0; while [ $i -lt 20 ]; do ((while :; do printf x; sleep 1; done) | nc -w 6 192.0.2.10 \(fixtures.tcpPort) >/dev/null) & i=$((i+1)); done; sleep 3; wait",
        ], timeoutInSeconds: 12)
    }
    try await Task.sleep(for: .seconds(2))
    let otherDuringQuota = await echoProbe(guests[1], port: fixtures.tcpPort)
    _ = try? await overload.value
    let victimEvents = try placement.events(for: 0)
    let quotaDenied = victimEvents.contains {
      ($0["kind"] as? String) == "flow-denied"
        && ($0["reason"] as? String) == "active-flow-limit"
    }

    try placement.closeSession(0)
    try await Task.sleep(for: .milliseconds(300))
    let closedLostNetwork = await echoProbe(
      guests[0], port: fixtures.tcpPort, expectedSuccess: false)
    let unrelatedAfterClose = await echoProbe(guests[1], port: fixtures.tcpPort)

    let crashIndex = 1
    placement.killForCrash(at: crashIndex)
    try await Task.sleep(for: .milliseconds(300))
    var affected = 0
    let expectedAffected: Int
    switch layout {
    case .dedicated:
      if await echoProbe(guests[crashIndex], port: fixtures.tcpPort, expectedSuccess: false) {
        affected += 1
      }
      let thirdAlive = await echoProbe(guests[2], port: fixtures.tcpPort)
      guard thirdAlive else { throw F07RunError.assertion("dedicated crash crossed sessions") }
      expectedAffected = 1
    case .shared:
      for index in 1..<count {
        if await echoProbe(guests[index], port: fixtures.tcpPort, expectedSuccess: false) {
          affected += 1
        }
      }
      expectedAffected = count - 1
    }
    var controlsResponsive = true
    for guest in guests {
      do {
        let result = try await guest.execute(["/bin/echo", "control-alive"])
        controlsResponsive = controlsResponsive && result.exitCode == 0
      } catch { controlsResponsive = false }
    }
    let allEvents = try placement.allEvents()
    let allowedIDs = Set(policies.map(\.runID))
    let crossLeak = layout == .shared && allEvents.contains { event in
      guard let sessionID = event["sessionID"] as? String else { return true }
      return !allowedIDs.contains(sessionID)
    }

    for guest in guests { try await guest.stop() }
    guests.removeAll()
    placement.closeAll()
    return F07Containment(
      layout: layout, sessionCount: count,
      malformedTrafficContained: malformedContained,
      flowQuotaContained: otherDuringQuota && quotaDenied,
      logicalCloseContained: closedLostNetwork && unrelatedAfterClose,
      helperCrashAffectedSessions: affected,
      expectedCrashAffectedSessions: expectedAffected,
      vmControlResponsiveAfterCrash: controlsResponsive,
      crossSessionEventLeak: crossLeak)
  } catch {
    for guest in guests { try? await guest.stop() }
    placement.closeAll()
    throw error
  }
}

@main
struct KoalaF07Command {
  static func main() async {
    do {
      let arguments = Array(CommandLine.arguments.dropFirst())
      guard arguments.first == "run" else { throw F07RunError.usage("expected run") }
      let artifactDirectory = URL(
        fileURLWithPath: try value(after: "--artifact-dir", in: arguments))
      let dedicatedExecutable = URL(
        fileURLWithPath: try value(after: "--dedicated-helper", in: arguments))
      let sharedExecutable = URL(
        fileURLWithPath: try value(after: "--shared-helper", in: arguments))
      let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: arguments))
      try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
      let bundle = try F02ArtifactBundle.load(from: artifactDirectory)
      let fixtures = try F06EchoFixtures()
      defer { fixtures.stop() }
      let prohibited = try F06HostNetwork.connectedIPv4Prefixes()
      let baselinePIDs = Set(try F07ProcessMetrics.inventory().map(\.pid))
      var samples: [F07Sample] = []
      for layout in F07Layout.allCases {
        for count in requestedSizes {
          let repetitions = count == 4 ? 3 : 1
          for repetition in 1...repetitions {
            let directory = evidence.appendingPathComponent(
              "\(layout.rawValue)-\(count)-r\(repetition)")
            samples.append(
              try await runSample(
                layout: layout, count: count, repetition: repetition, bundle: bundle,
                dedicatedExecutable: dedicatedExecutable,
                sharedExecutable: sharedExecutable, fixtures: fixtures,
                prohibited: prohibited, evidence: directory,
                baselinePIDs: baselinePIDs))
          }
        }
      }
      var containment: [F07Containment] = []
      for layout in F07Layout.allCases {
        containment.append(
          try await runContainment(
            layout: layout, bundle: bundle, dedicatedExecutable: dedicatedExecutable,
            sharedExecutable: sharedExecutable, fixtures: fixtures,
            prohibited: prohibited,
            evidence: evidence.appendingPathComponent("containment-\(layout.rawValue)")))
      }
      let dedicated32 = samples.contains {
        $0.layout == .dedicated && $0.sessionCount == 32 && $0.skippedReason == nil
      }
      let sharedContract = containment.first(where: { $0.layout == .shared }).map {
        $0.malformedTrafficContained && $0.flowQuotaContained && $0.logicalCloseContained
          && $0.helperCrashAffectedSessions == $0.expectedCrashAffectedSessions
          && $0.vmControlResponsiveAfterCrash && !$0.crossSessionEventLeak
      } ?? false
      let selection = F07Selection.choose(
        dedicatedRunnable: dedicated32, dedicatedWithinBudget: dedicated32,
        sharedContainmentMatchesContract: sharedContract)
      let report = F07Report(
        schemaVersion: 1, generatedAt: .now,
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
        machine: machineName(), physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
        configuredGuestMemoryBytes: guestMemoryBytes,
        perGuestAdmissionBytes: perGuestAdmissionBytes, hostReserveBytes: hostReserveBytes,
        requestedSizes: requestedSizes, flowLimitPerSession: flowLimit,
        latencyIterations: latencyIterations,
        throughputBytesPerSession: throughputBytes, samples: samples,
        containment: containment, selectedLayout: selection.0,
        selectionReason: selection.2, boundedPoolRequired: selection.1,
        runtimeManifestSHA256: try F02Hash.sha256(
          artifactDirectory.appendingPathComponent("manifest.json")),
        dedicatedHelperSHA256: try F02Hash.sha256(dedicatedExecutable),
        sharedHelperSHA256: try F02Hash.sha256(sharedExecutable))
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      encoder.dateEncodingStrategy = .iso8601
      var data = try encoder.encode(report)
      data.append(0x0a)
      try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
      FileHandle.standardOutput.write(data)
    } catch {
      FileHandle.standardError.write(Data("koala-f07: \(error)\n".utf8))
      exit(1)
    }
  }
}
