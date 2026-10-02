import Foundation

public enum F02Termination: String, Codable, Equatable, Sendable {
  case confirmedStopped
  case terminationUncertain
}

public struct F02CommandObservation: Codable, Sendable {
  public let argv: [String]
  public let exitCode: Int32
  public let stdout: String
  public let stderr: String
  public let stdoutDiscardedBytes: Int
  public let stderrDiscardedBytes: Int
}

public struct F02RunObservation: Codable, Sendable {
  public let handshake: F02Handshake
  public let command: F02CommandObservation
  public let termination: F02Termination
}

public struct F02Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let manifest: F02CompatibilityManifest
  public let devices: F02DeviceManifest
  public let firstRun: F02RunObservation
  public let secondRun: F02RunObservation
  public let marker: String
  public let nonzeroExit: Int32
  public let incompatibleRuntimeRejected: Bool
  public let neverReadyFailed: Bool
  public let neverReadyTermination: F02Termination
  public let serialTailBytes: Int

  public init(
    schemaVersion: Int = 1,
    generatedAt: Date,
    manifest: F02CompatibilityManifest,
    devices: F02DeviceManifest,
    firstRun: F02RunObservation,
    secondRun: F02RunObservation,
    marker: String,
    nonzeroExit: Int32,
    incompatibleRuntimeRejected: Bool,
    neverReadyFailed: Bool,
    neverReadyTermination: F02Termination,
    serialTailBytes: Int
  ) {
    self.schemaVersion = schemaVersion
    self.generatedAt = generatedAt
    self.manifest = manifest
    self.devices = devices
    self.firstRun = firstRun
    self.secondRun = secondRun
    self.marker = marker
    self.nonzeroExit = nonzeroExit
    self.incompatibleRuntimeRejected = incompatibleRuntimeRejected
    self.neverReadyFailed = neverReadyFailed
    self.neverReadyTermination = neverReadyTermination
    self.serialTailBytes = serialTailBytes
  }
}

public enum F02Error: Error, CustomStringConvertible {
  case usage(String)
  case invalidArtifact(String)
  case assertion(String)

  public var description: String {
    switch self {
    case .usage(let message), .invalidArtifact(let message), .assertion(let message):
      return message
    }
  }
}
