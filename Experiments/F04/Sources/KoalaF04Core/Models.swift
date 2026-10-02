import Foundation

public enum F04Capability: String, Codable, Sendable {
  case supported
  case unsupported
  case unknown
}

public enum F04AdmissionEvent: Sendable {
  case balloonRequested(UInt64)
  case guestAcknowledged(UInt64)
  case guestResponseMissing
  case guestUnresponsive
}

public struct F04AdmissionLedger: Codable, Equatable, Sendable {
  public let configuredRAMBytes: UInt64
  public let overheadAllowanceBytes: UInt64
  public private(set) var lastBalloonTargetBytes: UInt64?
  public private(set) var lastGuestReportedBytes: UInt64?
  public private(set) var guestResponsive = true

  public init(configuredRAMBytes: UInt64, overheadAllowanceBytes: UInt64) {
    self.configuredRAMBytes = configuredRAMBytes
    self.overheadAllowanceBytes = overheadAllowanceBytes
  }

  public var reservedBytes: UInt64 {
    configuredRAMBytes + overheadAllowanceBytes
  }

  public mutating func record(_ event: F04AdmissionEvent) {
    switch event {
    case .balloonRequested(let bytes):
      lastBalloonTargetBytes = bytes
    case .guestAcknowledged(let bytes):
      lastGuestReportedBytes = bytes
      guestResponsive = true
    case .guestResponseMissing, .guestUnresponsive:
      guestResponsive = false
    }
  }
}

public struct F04ProcessMemory: Codable, Equatable, Sendable {
  public let pid: Int32
  public let role: String
  public let path: String
  public let physFootprintBytes: UInt64
  public let residentBytes: UInt64
  public let privateResidentBytes: UInt64?
  public let sharedResidentBytes: UInt64?
}

public struct F04HostMemory: Codable, Equatable, Sendable {
  public let pageSize: UInt64
  public let freeBytes: UInt64
  public let activeBytes: UInt64
  public let inactiveBytes: UInt64
  public let wiredBytes: UInt64
  public let compressedBytes: UInt64
}

public struct F04GuestMemory: Codable, Equatable, Sendable {
  public let usageBytes: UInt64
  public let cacheBytes: UInt64
  public let anonBytes: UInt64
  public let limitBytes: UInt64
  public let provenance: String

  public init(
    usageBytes: UInt64,
    cacheBytes: UInt64,
    anonBytes: UInt64,
    limitBytes: UInt64,
    provenance: String
  ) {
    self.usageBytes = usageBytes
    self.cacheBytes = cacheBytes
    self.anonBytes = anonBytes
    self.limitBytes = limitBytes
    self.provenance = provenance
  }
}

public struct F04Sample: Codable, Equatable, Sendable {
  public let phase: String
  public let timestamp: Date
  public let balloonTargetBytes: UInt64
  public let guest: F04GuestMemory?
  public let host: F04HostMemory
  public let processes: [F04ProcessMemory]
  public let attributedPhysFootprintBytes: UInt64
  public let sharedBytesAggregation: String

  public init(
    phase: String,
    timestamp: Date,
    balloonTargetBytes: UInt64,
    guest: F04GuestMemory?,
    host: F04HostMemory,
    processes: [F04ProcessMemory]
  ) {
    self.phase = phase
    self.timestamp = timestamp
    self.balloonTargetBytes = balloonTargetBytes
    self.guest = guest
    self.host = host
    self.processes = F04Attribution.unique(processes)
    self.attributedPhysFootprintBytes = self.processes.reduce(0) {
      $0 + $1.physFootprintBytes
    }
    self.sharedBytesAggregation = "per-process-only; not summed as unique memory"
  }
}

public enum F04Attribution {
  public static func unique(_ processes: [F04ProcessMemory]) -> [F04ProcessMemory] {
    var seen = Set<Int32>()
    return processes.filter { seen.insert($0.pid).inserted }.sorted { $0.pid < $1.pid }
  }
}

public struct F04Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let configuredRAMBytes: UInt64
  public let inflatedTargetBytes: UInt64
  public let traditionalBalloonCount: Int
  public let freePageReporting: F04Capability
  public let networkHelper: String
  public let admissionBeforeBytes: UInt64
  public let admissionWhileGuestPausedBytes: UInt64
  public let pausedGuestProbe: Bool
  public let guestCacheReleaseMethod: String
  public let samples: [F04Sample]
  public let activeReclamationDecision: String
  public let runtimeManifestSHA256: String

  public init(
    schemaVersion: Int,
    generatedAt: Date,
    configuredRAMBytes: UInt64,
    inflatedTargetBytes: UInt64,
    traditionalBalloonCount: Int,
    freePageReporting: F04Capability,
    networkHelper: String,
    admissionBeforeBytes: UInt64,
    admissionWhileGuestPausedBytes: UInt64,
    pausedGuestProbe: Bool,
    guestCacheReleaseMethod: String,
    samples: [F04Sample],
    activeReclamationDecision: String,
    runtimeManifestSHA256: String
  ) {
    self.schemaVersion = schemaVersion
    self.generatedAt = generatedAt
    self.configuredRAMBytes = configuredRAMBytes
    self.inflatedTargetBytes = inflatedTargetBytes
    self.traditionalBalloonCount = traditionalBalloonCount
    self.freePageReporting = freePageReporting
    self.networkHelper = networkHelper
    self.admissionBeforeBytes = admissionBeforeBytes
    self.admissionWhileGuestPausedBytes = admissionWhileGuestPausedBytes
    self.pausedGuestProbe = pausedGuestProbe
    self.guestCacheReleaseMethod = guestCacheReleaseMethod
    self.samples = samples
    self.activeReclamationDecision = activeReclamationDecision
    self.runtimeManifestSHA256 = runtimeManifestSHA256
  }
}
