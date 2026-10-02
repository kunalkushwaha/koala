import Foundation

public enum F05CreationStrategy: String, Codable, CaseIterable, Sendable {
  case clone
  case sparseCopy
  case format
}

public enum F05DiskError: Error, CustomStringConvertible, Equatable, Sendable {
  case destinationExists(String)
  case hostSpaceExhausted(String)
  case unsupportedClone(String)
  case invalidDisk(String)
  case operation(String)

  public var description: String {
    switch self {
    case .destinationExists(let message), .hostSpaceExhausted(let message),
      .unsupportedClone(let message), .invalidDisk(let message), .operation(let message):
      message
    }
  }
}

public struct F05DiskMetrics: Codable, Equatable, Sendable {
  public let path: String
  public let logicalBytes: UInt64
  public let allocatedBytes: UInt64
  public let filesystemUUID: String
}

public struct F05Preparation: Codable, Equatable, Sendable {
  public let strategy: F05CreationStrategy
  public let capacityBytes: UInt64
  public let elapsedNanoseconds: UInt64
  public let availableBeforeBytes: UInt64
  public let availableAfterBytes: UInt64
  public let disk: F05DiskMetrics

  public var uniqueVolumeGrowthBytes: UInt64 {
    availableBeforeBytes > availableAfterBytes ? availableBeforeBytes - availableAfterBytes : 0
  }
}

public struct F05Admission: Equatable, Sendable {
  public let availableBytes: UInt64
  public let hostReserveBytes: UInt64
  public let pendingPreparationBytes: UInt64
  public let activeGrowthHeadroomBytes: UInt64

  public init(
    availableBytes: UInt64,
    hostReserveBytes: UInt64,
    pendingPreparationBytes: UInt64,
    activeGrowthHeadroomBytes: UInt64
  ) {
    self.availableBytes = availableBytes
    self.hostReserveBytes = hostReserveBytes
    self.pendingPreparationBytes = pendingPreparationBytes
    self.activeGrowthHeadroomBytes = activeGrowthHeadroomBytes
  }

  public func admits(initialAllocationBytes: UInt64, newGrowthHeadroomBytes: UInt64) -> Bool {
    let committed = hostReserveBytes.addingReportingOverflow(pendingPreparationBytes)
    guard !committed.overflow else { return false }
    let allActive = committed.partialValue.addingReportingOverflow(activeGrowthHeadroomBytes)
    guard !allActive.overflow, availableBytes >= allActive.partialValue else { return false }
    let remaining = availableBytes - allActive.partialValue
    let needed = initialAllocationBytes.addingReportingOverflow(newGrowthHeadroomBytes)
    return !needed.overflow && remaining >= needed.partialValue
  }
}

public struct F05BootResult: Codable, Sendable {
  public let strategy: F05CreationStrategy
  public let filesystemUUID: String
  public let marker: String
  public let booted: Bool

  public init(
    strategy: F05CreationStrategy,
    filesystemUUID: String,
    marker: String,
    booted: Bool
  ) {
    self.strategy = strategy
    self.filesystemUUID = filesystemUUID
    self.marker = marker
    self.booted = booted
  }
}

public struct F05CloneGrowth: Codable, Sendable {
  public let cloneCount: Int
  public let bytesOverwrittenPerClone: UInt64
  public let creationVolumeGrowthBytes: UInt64
  public let cowWriteVolumeGrowthBytes: UInt64
  public let summedPerFileAllocatedBytes: UInt64
  public let accountingRule: String

  public init(
    cloneCount: Int,
    bytesOverwrittenPerClone: UInt64,
    creationVolumeGrowthBytes: UInt64,
    cowWriteVolumeGrowthBytes: UInt64,
    summedPerFileAllocatedBytes: UInt64,
    accountingRule: String
  ) {
    self.cloneCount = cloneCount
    self.bytesOverwrittenPerClone = bytesOverwrittenPerClone
    self.creationVolumeGrowthBytes = creationVolumeGrowthBytes
    self.cowWriteVolumeGrowthBytes = cowWriteVolumeGrowthBytes
    self.summedPerFileAllocatedBytes = summedPerFileAllocatedBytes
    self.accountingRule = accountingRule
  }
}

public struct F05Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let filesystem: String
  public let templateSHA256Before: String
  public let templateSHA256After: String
  public let preparations: [F05Preparation]
  public let bootResults: [F05BootResult]
  public let cloneSecondBootMarker: String
  public let cloneGrowth: F05CloneGrowth
  public let guestENOSPCObserved: Bool
  public let guestENOSPCExitCode: Int32
  public let guestENOSPCRecoveryMarker: String
  public let corruptDiskRejected: Bool
  public let jobGrowthHeadroomBytes: UInt64
  public let persistentGrowthHeadroomBytes: UInt64
  public let cleanupRetryable: Bool

  public init(
    schemaVersion: Int,
    generatedAt: Date,
    filesystem: String,
    templateSHA256Before: String,
    templateSHA256After: String,
    preparations: [F05Preparation],
    bootResults: [F05BootResult],
    cloneSecondBootMarker: String,
    cloneGrowth: F05CloneGrowth,
    guestENOSPCObserved: Bool,
    guestENOSPCExitCode: Int32,
    guestENOSPCRecoveryMarker: String,
    corruptDiskRejected: Bool,
    jobGrowthHeadroomBytes: UInt64,
    persistentGrowthHeadroomBytes: UInt64,
    cleanupRetryable: Bool
  ) {
    self.schemaVersion = schemaVersion
    self.generatedAt = generatedAt
    self.filesystem = filesystem
    self.templateSHA256Before = templateSHA256Before
    self.templateSHA256After = templateSHA256After
    self.preparations = preparations
    self.bootResults = bootResults
    self.cloneSecondBootMarker = cloneSecondBootMarker
    self.cloneGrowth = cloneGrowth
    self.guestENOSPCObserved = guestENOSPCObserved
    self.guestENOSPCExitCode = guestENOSPCExitCode
    self.guestENOSPCRecoveryMarker = guestENOSPCRecoveryMarker
    self.corruptDiskRejected = corruptDiskRejected
    self.jobGrowthHeadroomBytes = jobGrowthHeadroomBytes
    self.persistentGrowthHeadroomBytes = persistentGrowthHeadroomBytes
    self.cleanupRetryable = cleanupRetryable
  }
}

public struct F05OperationResult: Codable, Sendable {
  public let schemaVersion: Int
  public let status: String
  public let code: String
  public let message: String
  public let destinationExists: Bool
  public let stagingExists: Bool
  public let retryable: Bool

  public init(
    schemaVersion: Int = 1,
    status: String,
    code: String,
    message: String,
    destinationExists: Bool,
    stagingExists: Bool,
    retryable: Bool
  ) {
    self.schemaVersion = schemaVersion
    self.status = status
    self.code = code
    self.message = message
    self.destinationExists = destinationExists
    self.stagingExists = stagingExists
    self.retryable = retryable
  }
}
