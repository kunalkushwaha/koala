import Foundation

public enum F09Error: Error, CustomStringConvertible {
  case invalid(String)
  case system(String, Int32)
  case assertion(String)

  public var description: String {
    switch self {
    case .invalid(let message), .assertion(let message): return message
    case .system(let operation, let code):
      return "\(operation) failed: \(String(cString: strerror(code))) (\(code))"
    }
  }
}

public struct F09Probe: Codable, Sendable {
  public let name: String
  public let expected: String
  public let actual: String
  public let passed: Bool
  public let detail: String

  public init(name: String, expected: String, actual: String, detail: String = "") {
    self.name = name
    self.expected = expected
    self.actual = actual
    self.passed = expected == actual
    self.detail = detail
  }
}

public struct F09RoleReport: Codable, Sendable {
  public let role: String
  public let pid: Int32
  public let openDescriptors: [Int32]
  public let probes: [F09Probe]
  public let sandboxed: Bool

  public init(
    role: String, pid: Int32, openDescriptors: [Int32], probes: [F09Probe],
    sandboxed: Bool = true
  ) {
    self.role = role
    self.pid = pid
    self.openDescriptors = openDescriptors
    self.probes = probes
    self.sandboxed = sandboxed
  }
}

public struct F09ExtractionReport: Codable, Sendable {
  public let written: [String]
  public let role: F09RoleReport

  public init(written: [String], role: F09RoleReport) {
    self.written = written
    self.role = role
  }
}

public struct F09WorkerReport: Codable, Sendable {
  public let role: String
  public let pid: Int32
  public let openDescriptors: [Int32]
  public let probes: [F09Probe]
  public let sandboxed: Bool
  public let vmBooted: Bool
  public let vsockControlWorked: Bool
  public let virtioFSWorked: Bool
  public let packetAttachment: String
  public let alternateAttachmentCount: Int

  public init(
    pid: Int32, openDescriptors: [Int32], probes: [F09Probe], vmBooted: Bool,
    vsockControlWorked: Bool, virtioFSWorked: Bool,
    packetAttachment: String = "VZFileHandleNetworkDeviceAttachment/SOCK_DGRAM",
    alternateAttachmentCount: Int = 0
  ) {
    self.role = "koala-vm"
    self.pid = pid
    self.openDescriptors = openDescriptors
    self.probes = probes
    self.sandboxed = true
    self.vmBooted = vmBooted
    self.vsockControlWorked = vsockControlWorked
    self.virtioFSWorked = virtioFSWorked
    self.packetAttachment = packetAttachment
    self.alternateAttachmentCount = alternateAttachmentCount
  }
}

public struct F09Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let sandboxMechanism: String
  public let signingMode: String
  public let distributionIdentityGate: String
  public let worker: F09WorkerReport
  public let network: F09RoleReport
  public let extractor: F09RoleReport
  public let positiveControls: [F09Probe]
  public let helperEOFRevoked: Bool
  public let freshSessionUsedNewDescriptors: Bool
  public let parentCanariesHeldAcrossSpawns: Bool
  public let binarySHA256: [String: String]
  public let workerCandidates: [String: String]
  public let workerProfileSHA256: [String: String]

  public init(
    worker: F09WorkerReport, network: F09RoleReport, extractor: F09RoleReport,
    positiveControls: [F09Probe], helperEOFRevoked: Bool,
    freshSessionUsedNewDescriptors: Bool,
    parentCanariesHeldAcrossSpawns: Bool = true, binarySHA256: [String: String],
    workerCandidates: [String: String] = [
      "AppSandbox-inherited-descriptors": "rejected",
      "Seatbelt-per-run": "passed",
    ],
    workerProfileSHA256: [String: String] = [:]
  ) {
    self.schemaVersion = 1
    self.generatedAt = .now
    self.sandboxMechanism = "Seatbelt-per-run"
    self.signingMode = "adhoc"
    self.distributionIdentityGate = "unavailable"
    self.worker = worker
    self.network = network
    self.extractor = extractor
    self.positiveControls = positiveControls
    self.helperEOFRevoked = helperEOFRevoked
    self.freshSessionUsedNewDescriptors = freshSessionUsedNewDescriptors
    self.parentCanariesHeldAcrossSpawns = parentCanariesHeldAcrossSpawns
    self.binarySHA256 = binarySHA256
    self.workerCandidates = workerCandidates
    self.workerProfileSHA256 = workerProfileSHA256
  }
}

public enum F09JSON {
  public static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  public static let decoder = JSONDecoder()

  public static func write<T: Encodable>(_ value: T, to descriptor: Int32) throws {
    var data = try encoder.encode(value)
    data.append(0x0a)
    try writeAll(data, descriptor: descriptor)
  }

  public static func writeAll(_ data: Data, descriptor: Int32) throws {
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let count = Darwin.write(
          descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if count < 0 {
          if errno == EINTR { continue }
          throw F09Error.system("write", errno)
        }
        offset += count
      }
    }
  }
}
