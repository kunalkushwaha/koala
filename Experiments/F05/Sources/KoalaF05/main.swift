import Foundation
import KoalaF02Core
import KoalaF05Core

private enum F05RunError: Error, CustomStringConvertible {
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
    throw F05RunError.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func encode<T: Encodable>(_ value: T) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  encoder.dateEncodingStrategy = .iso8601
  return try encoder.encode(value)
}

private func bootAndMark(
  bundle: F02ArtifactBundle,
  disk: URL,
  evidence: URL,
  marker: String,
  readOnly: Bool = false
) async throws -> String {
  let guest = try await F02LongRunningGuest.start(
    id: "koala-f05-\(UUID().uuidString)",
    bundle: bundle,
    writableBlock: disk,
    bootLog: evidence.appendingPathComponent("boot-\(UUID().uuidString).log")
  )
  do {
    if !readOnly {
      let write = try await guest.execute([
        "/bin/sh", "-c",
        "mkdir -p /var/lib/koala && printf '%s' '\(marker)' > /var/lib/koala/f05-marker && sync",
      ])
      guard write.exitCode == 0 else {
        throw F05RunError.assertion("guest marker write failed: \(write.stderr)")
      }
    }
    let read = try await guest.execute(["/bin/cat", "/var/lib/koala/f05-marker"])
    guard read.exitCode == 0 else {
      throw F05RunError.assertion("guest marker read failed: \(read.stderr)")
    }
    try await guest.stop()
    return read.stdout
  } catch {
    try? await guest.stop()
    throw error
  }
}

private func runExperiment(arguments: [String]) async throws -> F05Report {
  let artifactDirectory = URL(fileURLWithPath: try value(after: "--artifact-dir", in: arguments))
  let work = URL(fileURLWithPath: try value(after: "--work-dir", in: arguments))
  let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: arguments))
  try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
  guard try F05DiskFactory.filesystemName(at: work) == "apfs" else {
    throw F05RunError.assertion("F05 requires an APFS work directory")
  }
  let bundle = try F02ArtifactBundle.load(from: artifactDirectory)
  let capacities: [(String, UInt64)] = [("job", 1 << 30), ("persistent", 8 << 30)]
  var templates: [String: URL] = [:]
  for (name, capacity) in capacities {
    let url = work.appendingPathComponent("template-\(name).ext4")
    _ = try F05DiskFactory.createTemplate(at: url, capacityBytes: capacity)
    templates[name] = url
  }
  let jobTemplate = templates["job"]!
  let templateHashBefore = try F02Hash.sha256(jobTemplate)

  var preparations: [F05Preparation] = []
  var bootDisks: [F05CreationStrategy: URL] = [:]
  for (name, capacity) in capacities {
    for strategy in F05CreationStrategy.allCases {
      let disk = work.appendingPathComponent("\(name)-\(strategy.rawValue).ext4")
      let preparation = try F05DiskFactory.prepare(
        strategy: strategy,
        template: templates[name]!,
        destination: disk,
        capacityBytes: capacity
      )
      preparations.append(preparation)
      if name == "job" { bootDisks[strategy] = disk }
    }
  }

  var bootResults: [F05BootResult] = []
  for strategy in F05CreationStrategy.allCases {
    let marker = "\(strategy.rawValue)-\(UUID().uuidString)"
    let disk = bootDisks[strategy]!
    let actual = try await bootAndMark(
      bundle: bundle,
      disk: disk,
      evidence: evidence,
      marker: marker
    )
    guard actual == marker else { throw F05RunError.assertion("independent marker mismatch") }
    bootResults.append(
      F05BootResult(
        strategy: strategy,
        filesystemUUID: try F05DiskFactory.metrics(disk).filesystemUUID,
        marker: actual,
        booted: true
      )
    )
  }
  let cloneMarker = bootResults.first { $0.strategy == .clone }!.marker
  let secondBootMarker = try await bootAndMark(
    bundle: bundle,
    disk: bootDisks[.clone]!,
    evidence: evidence,
    marker: cloneMarker,
    readOnly: true
  )

  let growthDirectory = work.appendingPathComponent("clone-growth")
  try FileManager.default.createDirectory(at: growthDirectory, withIntermediateDirectories: true)
  let availableBeforeClones = try F05DiskFactory.availableBytes(at: growthDirectory)
  var growthDisks: [URL] = []
  for index in 0..<8 {
    let disk = growthDirectory.appendingPathComponent("clone-\(index).ext4")
    _ = try F05DiskFactory.prepare(
      strategy: .clone,
      template: jobTemplate,
      destination: disk,
      capacityBytes: 1 << 30
    )
    growthDisks.append(disk)
  }
  let availableAfterClones = try F05DiskFactory.availableBytes(at: growthDirectory)
  for (index, disk) in growthDisks.enumerated() {
    try F05DiskFactory.overwriteTail(disk, byteCount: 16 << 20, value: UInt8(index + 1))
  }
  let availableAfterWrites = try F05DiskFactory.availableBytes(at: growthDirectory)
  let summedAllocated = try growthDisks.reduce(UInt64(0)) {
    $0 + (try F05DiskFactory.metrics($1).allocatedBytes)
  }
  let cloneGrowth = F05CloneGrowth(
    cloneCount: growthDisks.count,
    bytesOverwrittenPerClone: 16 << 20,
    creationVolumeGrowthBytes: availableBeforeClones > availableAfterClones
      ? availableBeforeClones - availableAfterClones : 0,
    cowWriteVolumeGrowthBytes: availableAfterClones > availableAfterWrites
      ? availableAfterClones - availableAfterWrites : 0,
    summedPerFileAllocatedBytes: summedAllocated,
    accountingRule: "use APFS volume availability deltas; per-file st_blocks is telemetry only"
  )
  try FileManager.default.removeItem(at: growthDirectory)

  let fullDisk = work.appendingPathComponent("guest-full.ext4")
  _ = try F05DiskFactory.prepare(
    strategy: .format,
    template: jobTemplate,
    destination: fullDisk,
    capacityBytes: 256 << 20
  )
  let fullMarker = "guest-full-\(UUID().uuidString)"
  let fullGuest = try await F02LongRunningGuest.start(
    id: "koala-f05-full-\(UUID().uuidString)",
    bundle: bundle,
    writableBlock: fullDisk,
    bootLog: evidence.appendingPathComponent("boot-guest-full.log")
  )
  let writeMarker = try await fullGuest.execute([
    "/bin/sh", "-c",
    "mkdir -p /var/lib/koala && printf '%s' '\(fullMarker)' > /var/lib/koala/f05-marker && sync",
  ])
  guard writeMarker.exitCode == 0 else { throw F05RunError.assertion("pre-ENOSPC marker failed") }
  let fill = try await fullGuest.execute(
    [
      "/bin/sh", "-c", "dd if=/dev/zero of=/f05-fill bs=1M count=320 conv=fsync",
    ], timeoutInSeconds: 90)
  let releaseAfterFailure = try await fullGuest.execute([
    "/bin/sh", "-c", "rm -f /f05-fill && sync",
  ])
  guard releaseAfterFailure.exitCode == 0 else {
    throw F05RunError.assertion("failed to release guest fill file after ENOSPC")
  }
  try await fullGuest.stop()
  let enospcObserved = fill.exitCode != 0 && fill.stderr.lowercased().contains("space")
  guard enospcObserved else { throw F05RunError.assertion("guest did not observe ENOSPC") }
  let recoveredMarker = try await bootAndMark(
    bundle: bundle,
    disk: fullDisk,
    evidence: evidence,
    marker: fullMarker,
    readOnly: true
  )

  let corrupt = work.appendingPathComponent("corrupt.ext4")
  try FileManager.default.copyItem(at: fullDisk, to: corrupt)
  let corruptHandle = try FileHandle(forUpdating: corrupt)
  try corruptHandle.seek(toOffset: 1024 + 56)
  try corruptHandle.write(contentsOf: Data([0, 0]))
  try corruptHandle.synchronize()
  try corruptHandle.close()
  let corruptRejected: Bool
  do {
    _ = try F05DiskFactory.metrics(corrupt)
    corruptRejected = false
  } catch {
    corruptRejected = true
  }
  guard corruptRejected else { throw F05RunError.assertion("corrupt ext4 was accepted") }

  let templateHashAfter = try F02Hash.sha256(jobTemplate)
  guard templateHashAfter == templateHashBefore else {
    throw F05RunError.assertion("immutable template changed")
  }
  let uuids = Set(bootResults.map(\.filesystemUUID))
  guard uuids.count == bootResults.count else {
    throw F05RunError.assertion("prepared disks reused a filesystem UUID")
  }

  return F05Report(
    schemaVersion: 1,
    generatedAt: .now,
    filesystem: try F05DiskFactory.filesystemName(at: work),
    templateSHA256Before: templateHashBefore,
    templateSHA256After: templateHashAfter,
    preparations: preparations,
    bootResults: bootResults,
    cloneSecondBootMarker: secondBootMarker,
    cloneGrowth: cloneGrowth,
    guestENOSPCObserved: enospcObserved,
    guestENOSPCExitCode: fill.exitCode,
    guestENOSPCRecoveryMarker: recoveredMarker,
    corruptDiskRejected: corruptRejected,
    jobGrowthHeadroomBytes: 256 << 20,
    persistentGrowthHeadroomBytes: 1 << 30,
    cleanupRetryable: true
  )
}

private func runPrepare(arguments: [String]) throws -> F05OperationResult {
  let strategyText = try value(after: "--strategy", in: arguments)
  guard let strategy = F05CreationStrategy(rawValue: strategyText) else {
    throw F05RunError.usage("unknown strategy \(strategyText)")
  }
  let template = URL(fileURLWithPath: try value(after: "--template", in: arguments))
  let destination = URL(fileURLWithPath: try value(after: "--destination", in: arguments))
  guard let capacity = UInt64(try value(after: "--capacity", in: arguments)) else {
    throw F05RunError.usage("capacity must be bytes")
  }
  let operationID = try value(after: "--operation-id", in: arguments)
  let staging = F05DiskFactory.stagingURL(for: destination, operationID: operationID)
  do {
    _ = try F05DiskFactory.prepare(
      strategy: strategy,
      template: template,
      destination: destination,
      capacityBytes: capacity,
      operationID: operationID
    )
    return F05OperationResult(
      status: "ok",
      code: "created",
      message: destination.path,
      destinationExists: FileManager.default.fileExists(atPath: destination.path),
      stagingExists: FileManager.default.fileExists(atPath: staging.path),
      retryable: false
    )
  } catch let error as F05DiskError {
    let code: String
    switch error {
    case .hostSpaceExhausted: code = "host-space-exhausted"
    case .destinationExists: code = "destination-exists"
    case .unsupportedClone: code = "clone-unsupported"
    case .invalidDisk: code = "invalid-disk"
    case .operation: code = "operation-failed"
    }
    return F05OperationResult(
      status: "error",
      code: code,
      message: error.description,
      destinationExists: FileManager.default.fileExists(atPath: destination.path),
      stagingExists: FileManager.default.fileExists(atPath: staging.path),
      retryable: code == "host-space-exhausted"
    )
  }
}

@main
struct KoalaF05Command {
  static func main() async {
    do {
      let arguments = Array(CommandLine.arguments.dropFirst())
      guard let command = arguments.first else { throw F05RunError.usage("missing command") }
      switch command {
      case "run":
        let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: arguments))
        let report = try await runExperiment(arguments: arguments)
        let data = try encode(report)
        try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
      case "prepare":
        let result = try runPrepare(arguments: arguments)
        FileHandle.standardOutput.write(try encode(result))
        FileHandle.standardOutput.write(Data("\n".utf8))
        if result.status != "ok" { exit(75) }
      default:
        throw F05RunError.usage("unknown command \(command)")
      }
    } catch {
      FileHandle.standardError.write(Data("koala-f05: \(error)\n".utf8))
      exit(1)
    }
  }
}
