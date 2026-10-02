import Foundation

public enum F07Layout: String, Codable, CaseIterable, Sendable {
  case dedicated
  case shared
}

public struct F07ProcessMetric: Codable, Equatable, Sendable {
  public let pid: Int32
  public let role: String
  public let path: String
  public let physicalFootprintBytes: UInt64
  public let residentBytes: UInt64
  public let privateResidentBytes: UInt64?
  public let sharedResidentBytes: UInt64?
  public let userCPUTimeNanoseconds: UInt64
  public let systemCPUTimeNanoseconds: UInt64

  public init(
    pid: Int32, role: String, path: String, physicalFootprintBytes: UInt64,
    residentBytes: UInt64, privateResidentBytes: UInt64?, sharedResidentBytes: UInt64?,
    userCPUTimeNanoseconds: UInt64, systemCPUTimeNanoseconds: UInt64
  ) {
    self.pid = pid
    self.role = role
    self.path = path
    self.physicalFootprintBytes = physicalFootprintBytes
    self.residentBytes = residentBytes
    self.privateResidentBytes = privateResidentBytes
    self.sharedResidentBytes = sharedResidentBytes
    self.userCPUTimeNanoseconds = userCPUTimeNanoseconds
    self.systemCPUTimeNanoseconds = systemCPUTimeNanoseconds
  }
}

public struct F07Snapshot: Codable, Sendable {
  public let phase: String
  public let processes: [F07ProcessMetric]
  public let helperCount: Int
  public let frameworkProcessCount: Int
  public let helperPhysicalFootprintBytes: UInt64
  public let frameworkPhysicalFootprintBytes: UInt64
  public let helperCPUTimeNanoseconds: UInt64
  public let sharedBytesAggregation: String

  public init(phase: String, processes: [F07ProcessMetric]) {
    self.phase = phase
    self.processes = processes.sorted { $0.pid < $1.pid }
    let helpers = processes.filter { $0.role == "network-helper" }
    let framework = processes.filter { $0.role == "apple-virtualization-framework" }
    self.helperCount = helpers.count
    self.frameworkProcessCount = framework.count
    self.helperPhysicalFootprintBytes = helpers.reduce(0) { $0 + $1.physicalFootprintBytes }
    self.frameworkPhysicalFootprintBytes = framework.reduce(0) { $0 + $1.physicalFootprintBytes }
    self.helperCPUTimeNanoseconds = helpers.reduce(0) {
      $0 + $1.userCPUTimeNanoseconds + $1.systemCPUTimeNanoseconds
    }
    self.sharedBytesAggregation = "per-process-only; shared resident bytes are not summed as unique memory"
  }
}

public struct F07Sample: Codable, Sendable {
  public let layout: F07Layout
  public let sessionCount: Int
  public let repetition: Int
  public let skippedReason: String?
  public let startupMilliseconds: Double?
  public let teardownMilliseconds: Double?
  public let latencyMillisecondsPerRequest: Double?
  public let throughputMegabitsPerSecond: Double?
  public let idle: F07Snapshot?
  public let active: F07Snapshot?
  public let helperPIDs: [Int32]
  public let helpersReaped: Bool?
  public let frameworkReturnedToBaseline: Bool?

  public init(
    layout: F07Layout, sessionCount: Int, repetition: Int, skippedReason: String? = nil,
    startupMilliseconds: Double? = nil, teardownMilliseconds: Double? = nil,
    latencyMillisecondsPerRequest: Double? = nil,
    throughputMegabitsPerSecond: Double? = nil, idle: F07Snapshot? = nil,
    active: F07Snapshot? = nil, helperPIDs: [Int32] = [], helpersReaped: Bool? = nil,
    frameworkReturnedToBaseline: Bool? = nil
  ) {
    self.layout = layout
    self.sessionCount = sessionCount
    self.repetition = repetition
    self.skippedReason = skippedReason
    self.startupMilliseconds = startupMilliseconds
    self.teardownMilliseconds = teardownMilliseconds
    self.latencyMillisecondsPerRequest = latencyMillisecondsPerRequest
    self.throughputMegabitsPerSecond = throughputMegabitsPerSecond
    self.idle = idle
    self.active = active
    self.helperPIDs = helperPIDs
    self.helpersReaped = helpersReaped
    self.frameworkReturnedToBaseline = frameworkReturnedToBaseline
  }
}

public struct F07Containment: Codable, Sendable {
  public let layout: F07Layout
  public let sessionCount: Int
  public let malformedTrafficContained: Bool
  public let flowQuotaContained: Bool
  public let logicalCloseContained: Bool
  public let helperCrashAffectedSessions: Int
  public let expectedCrashAffectedSessions: Int
  public let vmControlResponsiveAfterCrash: Bool
  public let crossSessionEventLeak: Bool

  public init(
    layout: F07Layout, sessionCount: Int, malformedTrafficContained: Bool,
    flowQuotaContained: Bool, logicalCloseContained: Bool,
    helperCrashAffectedSessions: Int, expectedCrashAffectedSessions: Int,
    vmControlResponsiveAfterCrash: Bool, crossSessionEventLeak: Bool
  ) {
    self.layout = layout
    self.sessionCount = sessionCount
    self.malformedTrafficContained = malformedTrafficContained
    self.flowQuotaContained = flowQuotaContained
    self.logicalCloseContained = logicalCloseContained
    self.helperCrashAffectedSessions = helperCrashAffectedSessions
    self.expectedCrashAffectedSessions = expectedCrashAffectedSessions
    self.vmControlResponsiveAfterCrash = vmControlResponsiveAfterCrash
    self.crossSessionEventLeak = crossSessionEventLeak
  }
}

public struct F07Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let osVersion: String
  public let machine: String
  public let physicalMemoryBytes: UInt64
  public let configuredGuestMemoryBytes: UInt64
  public let perGuestAdmissionBytes: UInt64
  public let hostReserveBytes: UInt64
  public let requestedSizes: [Int]
  public let flowLimitPerSession: Int
  public let latencyIterations: Int
  public let throughputBytesPerSession: Int
  public let samples: [F07Sample]
  public let containment: [F07Containment]
  public let selectedLayout: F07Layout
  public let selectionReason: String
  public let boundedPoolRequired: Bool
  public let runtimeManifestSHA256: String
  public let dedicatedHelperSHA256: String
  public let sharedHelperSHA256: String

  public init(
    schemaVersion: Int, generatedAt: Date, osVersion: String, machine: String,
    physicalMemoryBytes: UInt64, configuredGuestMemoryBytes: UInt64,
    perGuestAdmissionBytes: UInt64, hostReserveBytes: UInt64, requestedSizes: [Int],
    flowLimitPerSession: Int, latencyIterations: Int,
    throughputBytesPerSession: Int, samples: [F07Sample],
    containment: [F07Containment], selectedLayout: F07Layout,
    selectionReason: String, boundedPoolRequired: Bool,
    runtimeManifestSHA256: String, dedicatedHelperSHA256: String,
    sharedHelperSHA256: String
  ) {
    self.schemaVersion = schemaVersion
    self.generatedAt = generatedAt
    self.osVersion = osVersion
    self.machine = machine
    self.physicalMemoryBytes = physicalMemoryBytes
    self.configuredGuestMemoryBytes = configuredGuestMemoryBytes
    self.perGuestAdmissionBytes = perGuestAdmissionBytes
    self.hostReserveBytes = hostReserveBytes
    self.requestedSizes = requestedSizes
    self.flowLimitPerSession = flowLimitPerSession
    self.latencyIterations = latencyIterations
    self.throughputBytesPerSession = throughputBytesPerSession
    self.samples = samples
    self.containment = containment
    self.selectedLayout = selectedLayout
    self.selectionReason = selectionReason
    self.boundedPoolRequired = boundedPoolRequired
    self.runtimeManifestSHA256 = runtimeManifestSHA256
    self.dedicatedHelperSHA256 = dedicatedHelperSHA256
    self.sharedHelperSHA256 = sharedHelperSHA256
  }
}

public enum F07Selection {
  public static func choose(
    dedicatedRunnable: Bool, dedicatedWithinBudget: Bool,
    sharedContainmentMatchesContract: Bool
  ) -> (F07Layout, Bool, String) {
    if dedicatedRunnable && dedicatedWithinBudget {
      return (
        .dedicated, false,
        "Dedicated helpers meet the provisional budget and limit helper failure or compromise to one VM."
      )
    }
    if sharedContainmentMatchesContract {
      return (
        .shared, false,
        "Dedicated helpers miss the provisional budget; shared placement preserves per-session policy isolation with an accepted all-session helper failure radius."
      )
    }
    return (
      .dedicated, true,
      "Neither extreme satisfies both budget and containment; evaluate a bounded pool before production."
    )
  }
}
