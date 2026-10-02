import Foundation

public enum F03RunPhase: String, Codable, Sendable {
  case authorized
  case starting
  case ready
  case stopping
  case stopped
  case interrupted
  case terminationUncertain
}

public struct F03Authorization: Codable, Sendable {
  public let schemaVersion: Int
  public let runID: UUID
  public let artifactDirectory: String
  public let createdAt: Date

  public init(
    schemaVersion: Int = 1,
    runID: UUID,
    artifactDirectory: String,
    createdAt: Date = Date()
  ) {
    self.schemaVersion = schemaVersion
    self.runID = runID
    self.artifactDirectory = artifactDirectory
    self.createdAt = createdAt
  }
}

public struct F03RunState: Codable, Sendable {
  public let schemaVersion: Int
  public let runID: UUID
  public let workerPID: Int32
  public let helperPID: Int32
  public let phase: F03RunPhase
  public let socketPath: String
  public let diskPath: String
  public let updatedAt: Date

  public init(
    schemaVersion: Int = 1,
    runID: UUID,
    workerPID: Int32,
    helperPID: Int32,
    phase: F03RunPhase,
    socketPath: String,
    diskPath: String,
    updatedAt: Date = Date()
  ) {
    self.schemaVersion = schemaVersion
    self.runID = runID
    self.workerPID = workerPID
    self.helperPID = helperPID
    self.phase = phase
    self.socketPath = socketPath
    self.diskPath = diskPath
    self.updatedAt = updatedAt
  }
}

public struct F03ControlRequest: Codable, Sendable {
  public let operation: String
  public let runID: UUID
  public let nonce: String
  public let authentication: String
}

public struct F03ControlResponse: Codable, Sendable {
  public let schemaVersion: Int
  public let runID: UUID
  public let nonce: String
  public let phase: F03RunPhase
  public let workerPID: Int32
  public let helperPID: Int32
  public let helperAlive: Bool
  public let proof: String
}

public struct F03LeaseObservation: Codable, Sendable {
  public let available: Bool
  public let path: String
}

public enum F03Error: Error, CustomStringConvertible {
  case invalid(String)
  case io(String)
  case authentication(String)

  public var description: String {
    switch self {
    case .invalid(let message), .io(let message), .authentication(let message):
      return message
    }
  }
}

public enum F03Paths {
  public static func authorization(_ root: URL) -> URL {
    root.appendingPathComponent("authorization.json")
  }

  public static func consumedAuthorization(_ root: URL) -> URL {
    root.appendingPathComponent("authorization.consumed.json")
  }

  public static func token(_ root: URL) -> URL {
    root.appendingPathComponent("control.token")
  }

  public static func state(_ root: URL) -> URL {
    root.appendingPathComponent("state.json")
  }

  public static func socket(_ root: URL) -> URL {
    root.appendingPathComponent("worker.sock")
  }

  public static func disk(_ root: URL) -> URL {
    root.appendingPathComponent("private-overlay.ext4")
  }

  public static func lease(_ root: URL) -> URL {
    root.appendingPathComponent("private-overlay.lease")
  }

  public static func journal(_ root: URL) -> URL {
    root.appendingPathComponent("journal.ndjson")
  }
}
