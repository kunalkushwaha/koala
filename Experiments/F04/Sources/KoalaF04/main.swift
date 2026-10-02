import Foundation
import KoalaF02Core
import KoalaF04Core

private enum F04RunError: Error, CustomStringConvertible {
  case usage(String)
  case assertion(String)

  var description: String {
    switch self {
    case .usage(let message), .assertion(let message): message
    }
  }
}

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F04RunError.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func guestMemory(_ guest: F02LongRunningGuest) async -> F04GuestMemory? {
  guard let value = try? await guest.guestMemory() else { return nil }
  return F04GuestMemory(
    usageBytes: value.usageBytes,
    cacheBytes: value.cacheBytes,
    anonBytes: value.anonBytes,
    limitBytes: value.limitBytes,
    provenance: "guest-reported-untrusted"
  )
}

private func sample(
  _ phase: String,
  target: UInt64,
  guest: F02LongRunningGuest,
  baselinePIDs: Set<Int32>
) async throws -> F04Sample {
  try await Task.sleep(for: .seconds(2))
  let inventory = try F04HostMetrics.processInventory()
  return F04Sample(
    phase: phase,
    timestamp: .now,
    balloonTargetBytes: target,
    guest: await guestMemory(guest),
    host: try F04HostMetrics.hostMemory(),
    processes: F04HostMetrics.attributableProcesses(
      baselinePIDs: baselinePIDs,
      current: inventory
    )
  )
}

@main
struct KoalaF04Command {
  static func main() async {
    var guest: F02LongRunningGuest?
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      let artifactDirectory = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
      let writable = URL(fileURLWithPath: try value(after: "--writable", in: args))
      let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: args))
      try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)

      let configured: UInt64 = 512 << 20
      let inflated: UInt64 = 256 << 20
      let baselinePIDs = Set(try F04HostMetrics.processInventory().map(\.pid))
      let bundle = try F02ArtifactBundle.load(from: artifactDirectory)
      let running = try await F02LongRunningGuest.start(
        id: "koala-f04-\(UUID().uuidString)",
        bundle: bundle,
        writableBlock: writable,
        bootLog: evidence.appendingPathComponent("boot.log"),
        memoryInBytes: configured
      )
      guest = running

      let devices = try await running.memoryDeviceInventory()
      guard devices.traditionalBalloonCount == 1 else {
        throw F04RunError.assertion("device profile does not contain one traditional balloon")
      }

      var ledger = F04AdmissionLedger(
        configuredRAMBytes: configured,
        overheadAllowanceBytes: 64 << 20
      )
      let admissionBefore = ledger.reservedBytes
      var samples: [F04Sample] = []
      samples.append(
        try await sample(
          "boot-idle", target: configured, guest: running, baselinePIDs: baselinePIDs)
      )

      let fill = try await running.execute(
        [
          "/bin/sh", "-c",
          "dd if=/dev/zero of=/koala-f04-cache bs=1M count=160 conv=fsync >/dev/null 2>&1 && cat /koala-f04-cache >/dev/null",
        ], timeoutInSeconds: 90)
      guard fill.exitCode == 0 else {
        throw F04RunError.assertion("cache workload failed: \(fill.stderr)")
      }
      samples.append(
        try await sample(
          "cache-filled", target: configured, guest: running, baselinePIDs: baselinePIDs)
      )

      ledger.record(.balloonRequested(inflated))
      let actualInflated = try await running.setBalloonTarget(inflated)
      samples.append(
        try await sample(
          "balloon-inflated", target: actualInflated, guest: running, baselinePIDs: baselinePIDs)
      )

      let release = try await running.execute([
        "/bin/sh", "-c",
        "rm -f /koala-f04-cache; sync",
      ])
      guard release.exitCode == 0 else {
        throw F04RunError.assertion("cache release failed: \(release.stderr)")
      }
      samples.append(
        try await sample(
          "cache-released", target: actualInflated, guest: running, baselinePIDs: baselinePIDs)
      )

      ledger.record(.balloonRequested(configured))
      let actualDeflated = try await running.setBalloonTarget(configured)
      samples.append(
        try await sample(
          "balloon-deflated", target: actualDeflated, guest: running, baselinePIDs: baselinePIDs)
      )

      try await running.pause()
      ledger.record(.guestUnresponsive)
      ledger.record(.balloonRequested(inflated))
      _ = try await running.setBalloonTarget(inflated)
      let admissionPaused = ledger.reservedBytes
      try await Task.sleep(for: .seconds(1))
      try await running.resume()
      _ = try await running.setBalloonTarget(configured)

      guard admissionBefore == admissionPaused else {
        throw F04RunError.assertion("paused guest changed the admission reservation")
      }
      let filled = samples.first { $0.phase == "cache-filled" }!.attributedPhysFootprintBytes
      let reclaimed = samples.first { $0.phase == "cache-released" }!.attributedPhysFootprintBytes
      let decision =
        reclaimed + (16 << 20) < filled
        ? "eligible-for-bounded-policy-prototype; admission credit remains forbidden"
        : "retain-passive-device; no reliable host-footprint reduction observed"

      let report = F04Report(
        schemaVersion: 1,
        generatedAt: .now,
        configuredRAMBytes: configured,
        inflatedTargetBytes: inflated,
        traditionalBalloonCount: devices.traditionalBalloonCount,
        freePageReporting: devices.freePageReporting ? .supported : .unsupported,
        networkHelper: "not-launched",
        admissionBeforeBytes: admissionBefore,
        admissionWhileGuestPausedBytes: admissionPaused,
        pausedGuestProbe: true,
        guestCacheReleaseMethod: "unlink+sync; selected lean runtime mounts /proc/sys read-only",
        samples: samples,
        activeReclamationDecision: decision,
        runtimeManifestSHA256: try F02Hash.sha256(
          artifactDirectory.appendingPathComponent("manifest.json")
        )
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      encoder.dateEncodingStrategy = .iso8601
      let output = try encoder.encode(report)
      try output.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
      FileHandle.standardOutput.write(output)
      FileHandle.standardOutput.write(Data("\n".utf8))
      try await running.stop()
      guest = nil
    } catch {
      if let guest { try? await guest.stop() }
      FileHandle.standardError.write(Data("koala-f04: \(error)\n".utf8))
      exit(1)
    }
  }
}
