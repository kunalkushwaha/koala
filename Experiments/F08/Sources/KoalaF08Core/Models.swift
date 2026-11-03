import Foundation

public enum F08Error: Error, CustomStringConvertible, Sendable {
  case usage(String)
  case invalidArtifact(String)
  case incompatible(String)
  case assertion(String)
  case system(String)

  public var description: String {
    switch self {
    case .usage(let message), .invalidArtifact(let message), .incompatible(let message),
      .assertion(let message), .system(let message):
      message
    }
  }
}

public struct F08DiskArtifact: Codable, Equatable, Sendable {
  public let diskMiB: Int
  public let file: String
  public let sha256: String

  public init(diskMiB: Int, file: String, sha256: String) {
    self.diskMiB = diskMiB
    self.file = file
    self.sha256 = sha256
  }
}

public struct F08Manifest: Codable, Equatable, Sendable {
  public let schemaVersion: Int
  public let catalogID: String
  public let profile: String
  public let platform: String
  public let ubuntuReference: String
  public let ubuntuDigest: String
  public let systemdVersion: String
  public let dockerVersion: String
  public let containerdVersion: String
  public let buildxVersion: String
  public let adapterCommit: String
  public let guestProtocolMajor: Int
  public let deviceProfileMajor: Int
  public let kernelSourceSHA256: String
  public let kernelConfigSHA256: String
  public let kernelSHA256: String
  public let vminitdSHA256: String
  public let vmexecSHA256: String
  public let rootTarSHA256: String
  public let packageLockSHA256: String
  public let disks: [F08DiskArtifact]

  public init(
    catalogID: String,
    ubuntuReference: String,
    ubuntuDigest: String,
    systemdVersion: String,
    dockerVersion: String,
    containerdVersion: String,
    buildxVersion: String,
    adapterCommit: String,
    kernelSourceSHA256: String,
    kernelConfigSHA256: String,
    kernelSHA256: String,
    vminitdSHA256: String,
    vmexecSHA256: String,
    rootTarSHA256: String,
    packageLockSHA256: String,
    disks: [F08DiskArtifact]
  ) {
    self.schemaVersion = 1
    self.catalogID = catalogID
    self.profile = "full"
    self.platform = "linux/arm64"
    self.ubuntuReference = ubuntuReference
    self.ubuntuDigest = ubuntuDigest
    self.systemdVersion = systemdVersion
    self.dockerVersion = dockerVersion
    self.containerdVersion = containerdVersion
    self.buildxVersion = buildxVersion
    self.adapterCommit = adapterCommit
    self.guestProtocolMajor = 3
    self.deviceProfileMajor = 1
    self.kernelSourceSHA256 = kernelSourceSHA256
    self.kernelConfigSHA256 = kernelConfigSHA256
    self.kernelSHA256 = kernelSHA256
    self.vminitdSHA256 = vminitdSHA256
    self.vmexecSHA256 = vmexecSHA256
    self.rootTarSHA256 = rootTarSHA256
    self.packageLockSHA256 = packageLockSHA256
    self.disks = disks
  }
}

public struct F08Probe: Codable, Sendable {
  public let name: String
  public let expected: String
  public let exitCode: Int32
  public let stdout: String
  public let stderr: String

  public init(name: String, expected: String, exitCode: Int32, stdout: String, stderr: String) {
    self.name = name
    self.expected = expected
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }

  public var passed: Bool {
    switch expected {
    case "success": exitCode == 0
    case "failure": exitCode != 0
    default: false
    }
  }
}

public struct F08BootRecord: Codable, Sendable {
  public let kind: String
  public let memoryMiB: Int
  public let diskMiB: Int
  public let bootMilliseconds: Double
  public let terminationMethod: String
  public let probes: [F08Probe]

  public init(
    kind: String, memoryMiB: Int, diskMiB: Int, bootMilliseconds: Double,
    terminationMethod: String, probes: [F08Probe]
  ) {
    self.kind = kind
    self.memoryMiB = memoryMiB
    self.diskMiB = diskMiB
    self.bootMilliseconds = bootMilliseconds
    self.terminationMethod = terminationMethod
    self.probes = probes
  }
}

public struct F08StorageRecord: Codable, Sendable {
  public let logicalBytes: UInt64
  public let allocatedBeforeBytes: UInt64
  public let allocatedAfterBytes: UInt64
  public let guestTotalBytes: UInt64
  public let guestFreeAfterWorkflowBytes: UInt64
  public let engineMountSource: String
  public let engineFilesystem: String
  public let engineOutsideControlOverlay: Bool
  public let fillReachedENOSPC: Bool
  public let recoveredAfterFill: Bool
}

public struct F08Defaults: Codable, Equatable, Sendable {
  public let cpus: Int
  public let memoryMiB: Int
  public let diskMiB: Int
}

public struct F08MemoryCandidateRecord: Codable, Sendable {
  public let memoryMiB: Int
  public let diskMiB: Int
  public let workflowPassed: Bool
  public let minimumAvailableKiB: UInt64?
  public let requiredHeadroomKiB: UInt64
  public let guestFreeBytes: UInt64?
  public let qualified: Bool
  public let reason: String
}

public enum F08DefaultSelection {
  public static func qualifies(
    memoryMiB: Int,
    minimumAvailableKiB: UInt64,
    guestFreeBytes: UInt64,
    workflowPassed: Bool
  ) -> Bool {
    workflowPassed
      && minimumAvailableKiB >= UInt64(memoryMiB) * 1024 / 4
      && guestFreeBytes >= 2 * 1024 * 1024 * 1024
  }
}

public struct F08Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let osVersion: String
  public let machine: String
  public let manifestSHA256: String
  public let helperSHA256: String
  public let boots: [F08BootRecord]
  public let storage: F08StorageRecord
  public let kernelRelease: String
  public let kernelFeatures: [String: String]
  public let packageVersions: [String: String]
  public let memoryCandidates: [F08MemoryCandidateRecord]
  public let selectedDefaults: F08Defaults
  public let unsupportedPairRejected: Bool
  public let oneFileHandleNIC: Bool
  public let privilegedContainerBoundaryHeld: Bool
  public let persistedAcrossCleanRestart: Bool
  public let persistedAcrossForcedRestart: Bool
  public let helperEventsFile: String

  public init(
    generatedAt: Date = .now,
    osVersion: String,
    machine: String,
    manifestSHA256: String,
    helperSHA256: String,
    boots: [F08BootRecord],
    storage: F08StorageRecord,
    kernelRelease: String,
    kernelFeatures: [String: String],
    packageVersions: [String: String],
    memoryCandidates: [F08MemoryCandidateRecord],
    selectedDefaults: F08Defaults,
    unsupportedPairRejected: Bool,
    oneFileHandleNIC: Bool,
    privilegedContainerBoundaryHeld: Bool,
    persistedAcrossCleanRestart: Bool,
    persistedAcrossForcedRestart: Bool,
    helperEventsFile: String
  ) {
    self.schemaVersion = 1
    self.generatedAt = generatedAt
    self.osVersion = osVersion
    self.machine = machine
    self.manifestSHA256 = manifestSHA256
    self.helperSHA256 = helperSHA256
    self.boots = boots
    self.storage = storage
    self.kernelRelease = kernelRelease
    self.kernelFeatures = kernelFeatures
    self.packageVersions = packageVersions
    self.memoryCandidates = memoryCandidates
    self.selectedDefaults = selectedDefaults
    self.unsupportedPairRejected = unsupportedPairRejected
    self.oneFileHandleNIC = oneFileHandleNIC
    self.privilegedContainerBoundaryHeld = privilegedContainerBoundaryHeld
    self.persistedAcrossCleanRestart = persistedAcrossCleanRestart
    self.persistedAcrossForcedRestart = persistedAcrossForcedRestart
    self.helperEventsFile = helperEventsFile
  }
}

public enum F08Compatibility {
  public static let catalogID = "ubuntu-24.04-full-arm64-v1"
  public static let ubuntuDigest =
    "sha256:a853f94d226358a79c740cfc7bce0c289748f3fe3488d921d038ccd752c61b60"
  public static let adapterCommit = "bc994b88df46207fad7775b0eabc51947e315881"
  // MAC11 (R05B3 on the Mac): Linux 6.18.60, the lean kernel's release; the
  // config is containerization's config-arm64, unchanged.
  public static let kernelSourceSHA256 =
    "3c2f44ef6acc021a7ad444d9a2e6ec1ef488ff09368793d0004a6080f69d621e"
  public static let kernelConfigSHA256 =
    "dedb03de6d686534efbca3a90bac304721e818bd96bc421b4d2213724a4e260b"
  public static let kernelSHA256 =
    "d6e8ac1101238970377ef57992b425393c6739706f1a57dbf5c6e192f55e9822"

  public static func validate(
    manifest: F08Manifest,
    requestedProfile: String = "full",
    requestedPlatform: String = "linux/arm64",
    requestedCatalogID: String = catalogID
  ) throws {
    guard manifest.schemaVersion == 1 else {
      throw F08Error.incompatible("IMAGE_INCOMPATIBLE: unsupported F08 manifest schema")
    }
    guard requestedCatalogID == manifest.catalogID, manifest.catalogID == catalogID else {
      throw F08Error.incompatible(
        "IMAGE_INCOMPATIBLE: full profile requires the curated catalog artifact")
    }
    guard requestedProfile == "full", manifest.profile == "full" else {
      throw F08Error.incompatible("IMAGE_INCOMPATIBLE: artifact supports profile=full only")
    }
    guard requestedPlatform == "linux/arm64", manifest.platform == "linux/arm64" else {
      throw F08Error.incompatible("IMAGE_INCOMPATIBLE: artifact supports linux/arm64 only")
    }
    guard manifest.ubuntuDigest == ubuntuDigest else {
      throw F08Error.incompatible(
        "IMAGE_INCOMPATIBLE: Ubuntu digest is not the pinned catalog digest")
    }
    guard manifest.adapterCommit == adapterCommit,
      manifest.guestProtocolMajor == 3, manifest.deviceProfileMajor == 1
    else {
      throw F08Error.incompatible("IMAGE_INCOMPATIBLE: runtime family is incompatible")
    }
    guard manifest.kernelSourceSHA256 == kernelSourceSHA256,
      manifest.kernelConfigSHA256 == kernelConfigSHA256,
      manifest.kernelSHA256 == kernelSHA256
    else {
      throw F08Error.incompatible(
        "IMAGE_INCOMPATIBLE: full-profile kernel identity is incompatible")
    }
    guard Set(manifest.disks.map(\.diskMiB)) == Set([8192, 12288]) else {
      throw F08Error.incompatible("IMAGE_INCOMPATIBLE: expected 8 GiB and 12 GiB disk candidates")
    }
  }
}
