import Foundation
import KoalaCore

public enum ResourceProfile: String, Codable, Sendable {
    case lean
    case full
}

public struct ResourceBudget: Codable, Equatable, Sendable {
    public static let mib: Int64 = 1_048_576
    public static let gib: Int64 = 1_073_741_824

    public let minimumHostMemoryReserveBytes: Int64
    public let hostMemoryReservePercent: Int64
    public let minimumDiskReserveBytes: Int64
    public let diskReservePercent: Int64
    public let leanOverheadBytes: Int64
    public let fullOverheadBytes: Int64
    public let jobGrowthBytes: Int64
    public let persistentGrowthBytes: Int64
    public let maximumConcurrentStarts: Int
    public let maximumConcurrentPreparations: Int
    public let sampleMaximumAgeSeconds: TimeInterval
    public let pressureStopConcurrency: Int
    public let pressureStopDeadlineSeconds: TimeInterval

    public static let production = ResourceBudget(
        minimumHostMemoryReserveBytes: 4 * gib, hostMemoryReservePercent: 20,
        minimumDiskReserveBytes: 2 * gib, diskReservePercent: 2,
        leanOverheadBytes: 192 * mib, fullOverheadBytes: 256 * mib,
        jobGrowthBytes: 256 * mib, persistentGrowthBytes: gib,
        maximumConcurrentStarts: 4, maximumConcurrentPreparations: 2,
        sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 4,
        pressureStopDeadlineSeconds: 5)

    public init(
        minimumHostMemoryReserveBytes: Int64, hostMemoryReservePercent: Int64,
        minimumDiskReserveBytes: Int64, diskReservePercent: Int64,
        leanOverheadBytes: Int64, fullOverheadBytes: Int64,
        jobGrowthBytes: Int64, persistentGrowthBytes: Int64,
        maximumConcurrentStarts: Int, maximumConcurrentPreparations: Int,
        sampleMaximumAgeSeconds: TimeInterval, pressureStopConcurrency: Int,
        pressureStopDeadlineSeconds: TimeInterval
    ) {
        self.minimumHostMemoryReserveBytes = minimumHostMemoryReserveBytes
        self.hostMemoryReservePercent = hostMemoryReservePercent
        self.minimumDiskReserveBytes = minimumDiskReserveBytes
        self.diskReservePercent = diskReservePercent
        self.leanOverheadBytes = leanOverheadBytes
        self.fullOverheadBytes = fullOverheadBytes
        self.jobGrowthBytes = jobGrowthBytes
        self.persistentGrowthBytes = persistentGrowthBytes
        self.maximumConcurrentStarts = maximumConcurrentStarts
        self.maximumConcurrentPreparations = maximumConcurrentPreparations
        self.sampleMaximumAgeSeconds = sampleMaximumAgeSeconds
        self.pressureStopConcurrency = pressureStopConcurrency
        self.pressureStopDeadlineSeconds = pressureStopDeadlineSeconds
    }

    public func validate() throws {
        guard minimumHostMemoryReserveBytes >= 0,
              (0...100).contains(hostMemoryReservePercent),
              minimumDiskReserveBytes >= 0,
              (0...100).contains(diskReservePercent),
              leanOverheadBytes > 0, fullOverheadBytes > 0,
              jobGrowthBytes >= 0, persistentGrowthBytes >= 0,
              maximumConcurrentStarts > 0, maximumConcurrentPreparations > 0,
              sampleMaximumAgeSeconds > 0, pressureStopConcurrency > 0,
              pressureStopDeadlineSeconds > 0 else {
            throw ResourceAdmissionError.invalidBudget
        }
    }

    public func memoryReserve(physicalBytes: Int64) throws -> Int64 {
        try percentageReserve(
            total: physicalBytes, percent: hostMemoryReservePercent,
            minimum: minimumHostMemoryReserveBytes)
    }

    public func diskReserve(capacityBytes: Int64) throws -> Int64 {
        try percentageReserve(
            total: capacityBytes, percent: diskReservePercent,
            minimum: minimumDiskReserveBytes)
    }

    public func overhead(for profile: ResourceProfile) -> Int64 {
        profile == .lean ? leanOverheadBytes : fullOverheadBytes
    }

    public func growth(for mode: VMMode) -> Int64 {
        mode == .job ? jobGrowthBytes : persistentGrowthBytes
    }

    private func percentageReserve(
        total: Int64, percent: Int64, minimum: Int64
    ) throws -> Int64 {
        guard total > 0 else { throw ResourceAdmissionError.invalidSample("nonpositive capacity") }
        let quotient = total / 100
        let remainder = total % 100
        let (whole, overflow1) = quotient.multipliedReportingOverflow(by: percent)
        let (fraction, overflow2) = remainder.multipliedReportingOverflow(by: percent)
        let (sum, overflow3) = whole.addingReportingOverflow(fraction / 100)
        guard !overflow1, !overflow2, !overflow3 else {
            throw ResourceAdmissionError.arithmeticOverflow
        }
        return max(minimum, sum)
    }
}

public enum PressureLevel: String, Codable, Sendable {
    case normal
    case low
    case critical
    case unavailable
}

public enum MemoryPressureSignal: String, Codable, Sendable {
    case normal
    case warning
    case critical
    case unavailable
}

public struct HostResourceSample: Codable, Equatable, Sendable {
    public let sampledAt: Date
    public let physicalMemoryBytes: Int64
    public let availableMemoryBytes: Int64
    public let memoryPressure: MemoryPressureSignal
    public let filesystemCapacityBytes: Int64
    public let filesystemAvailableBytes: Int64
    public let filesystemDevice: UInt64

    public init(
        sampledAt: Date, physicalMemoryBytes: Int64, availableMemoryBytes: Int64,
        memoryPressure: MemoryPressureSignal, filesystemCapacityBytes: Int64,
        filesystemAvailableBytes: Int64, filesystemDevice: UInt64
    ) {
        self.sampledAt = sampledAt
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.memoryPressure = memoryPressure
        self.filesystemCapacityBytes = filesystemCapacityBytes
        self.filesystemAvailableBytes = filesystemAvailableBytes
        self.filesystemDevice = filesystemDevice
    }
}

public protocol HostResourceSampling: Sendable {
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample
}

public enum MetricProvenance: String, Codable, Sendable {
    case configured
    case hostObserved
    case derivedReservation
    case guestReportedUntrusted
    case unavailable
}

public struct ResourceMetric: Codable, Equatable, Sendable {
    public let value: Int64?
    public let unit: String
    public let provenance: MetricProvenance
    public let sampledAt: Date
    public let source: String
    public let unavailableReason: String?

    public init(
        value: Int64?, unit: String, provenance: MetricProvenance,
        sampledAt: Date, source: String, unavailableReason: String? = nil
    ) {
        self.value = value
        self.unit = unit
        self.provenance = provenance
        self.sampledAt = sampledAt
        self.source = source
        self.unavailableReason = unavailableReason
    }

    public static func unavailable(
        unit: String, sampledAt: Date, source: String, reason: String
    ) -> ResourceMetric {
        ResourceMetric(
            value: nil, unit: unit, provenance: .unavailable,
            sampledAt: sampledAt, source: source, unavailableReason: reason)
    }
}

public struct ProcessIdentity: Codable, Equatable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

public struct ProcessResourceMetrics: Codable, Equatable, Sendable {
    public let physicalFootprint: ResourceMetric
    public let userCPUTime: ResourceMetric
    public let systemCPUTime: ResourceMetric
}

public struct FileResourceMetrics: Codable, Equatable, Sendable {
    public let logicalBytes: ResourceMetric
    public let allocatedBytes: ResourceMetric
    public let device: UInt64
}

public struct ResourceReport: Codable, Equatable, Sendable {
    public let hostPhysicalMemory: ResourceMetric
    public let hostAvailableMemory: ResourceMetric
    public let hostMemoryReserve: ResourceMetric
    public let configuredGuestMemory: ResourceMetric
    public let reservedHostOverhead: ResourceMetric
    public let guestReportedMemory: ResourceMetric?
    public let worker: ProcessResourceMetrics?
    public let helper: ProcessResourceMetrics?
    public let virtualizationProcess: ProcessResourceMetrics?
    public let filesystemCapacity: ResourceMetric
    public let filesystemAvailable: ResourceMetric
    public let filesystemReserve: ResourceMetric
    public let preparationReservations: ResourceMetric
    public let growthReservations: ResourceMetric
    public let files: [FileResourceMetrics]
}

public struct AdmissionDecision: Codable, Equatable, Sendable {
    public let sample: HostResourceSample
    public let reservations: ResourceReservationSnapshot
}

public enum PressureReason: String, Codable, Sendable {
    case memory
    case disk
}

public enum PressureStopResult: String, Codable, Sendable {
    case confirmed
    case terminationUncertain
}

public protocol PressureResponding: Sendable {
    func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult
}

public struct NoopPressureResponder: PressureResponding {
    public init() {}
    public func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult { .terminationUncertain }
}

public struct PressureAction: Codable, Equatable, Sendable {
    public let runID: String
    public let reason: PressureReason
    public let result: PressureStopResult
}

public struct PressureReport: Codable, Equatable, Sendable {
    public let memory: PressureLevel
    public let disk: PressureLevel
    public let overall: PressureLevel
    public let actions: [PressureAction]
}

public enum ResourceAdmissionError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidBudget
    case invalidSample(String)
    case staleSample
    /// W10C: `cause` says which resource: memory pressure or disk space.
    case pressure(PressureLevel, cause: String)
    case filesystemMismatch(expected: UInt64, actual: UInt64)
    case arithmeticOverflow
    case cancelled

    public var description: String {
        switch self {
        case .invalidBudget: "invalid resource budget"
        case .invalidSample(let reason): "invalid host sample: \(reason)"
        case .staleSample: "host sample is stale"
        case .pressure(let level, let cause): "resource pressure is \(level.rawValue): \(cause)"
        case .filesystemMismatch(let expected, let actual):
            "filesystem mismatch: expected \(expected), actual \(actual)"
        case .arithmeticOverflow: "resource accounting overflow"
        case .cancelled: "resource admission cancelled"
        }
    }
}

/// W18: what admission would decide now, in the store's own terms, for
/// `koala system info`. Read-only: computing it stops nothing.
public struct AdmissionCapacityReport: Codable, Equatable, Sendable {
    public struct Memory: Codable, Equatable, Sendable {
        public let physicalBytes: Int64
        public let hostReserveBytes: Int64
        /// Guest memory and host overhead reserved by live runs.
        public let reservedBytes: Int64
        /// physical − host reserve − reserved, at least 0.
        public let availableBytes: Int64
        public let pressure: String
        public let pressureSource: String
        public let leanOverheadBytes: Int64
        public let fullOverheadBytes: Int64
    }
    public struct Disk: Codable, Equatable, Sendable {
        public let capacityBytes: Int64
        public let freeBytes: Int64
        public let hostReserveBytes: Int64
        /// Preparations and disk growth promised to live runs.
        public let promisedBytes: Int64
        /// free − host reserve − promised, at least 0.
        public let availableBytes: Int64
    }
    public let acceptingNewVMs: Bool
    public let reason: String?
    public let runningVMs: Int
    public let memory: Memory
    public let disk: Disk
}
