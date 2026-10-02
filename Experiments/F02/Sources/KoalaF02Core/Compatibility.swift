import Foundation

public enum F02Constants {
  public static let adapterCommit = "bc994b88df46207fad7775b0eabc51947e315881"
  public static let adapterVersion = "0.47.0"
  public static let upstreamService = "com.apple.containerization.sandbox.v3"
  public static let upstreamPort: UInt32 = 1024
  public static let protocolMajor = 1
  public static let protocolMinor = 0
  public static let requiredFeatures = ["exec", "exit-status", "persistent-overlay", "prepare"]
  public static let maximumOutputBytes = 1 << 20
  public static let maximumSerialBytes = 64 << 10
}

public struct F02CompatibilityManifest: Codable, Equatable, Sendable {
  public let schemaVersion: Int
  public let adapterCommit: String
  public let vminitReference: String
  public let vminitDigest: String
  public let baseReference: String
  public let baseDigest: String
  public let kernelSHA256: String
  public let initSHA256: String
  public let baseSHA256: String
  public let writableSHA256: String

  public init(
    schemaVersion: Int = 1,
    adapterCommit: String = F02Constants.adapterCommit,
    vminitReference: String,
    vminitDigest: String,
    baseReference: String,
    baseDigest: String,
    kernelSHA256: String,
    initSHA256: String,
    baseSHA256: String,
    writableSHA256: String
  ) {
    self.schemaVersion = schemaVersion
    self.adapterCommit = adapterCommit
    self.vminitReference = vminitReference
    self.vminitDigest = vminitDigest
    self.baseReference = baseReference
    self.baseDigest = baseDigest
    self.kernelSHA256 = kernelSHA256
    self.initSHA256 = initSHA256
    self.baseSHA256 = baseSHA256
    self.writableSHA256 = writableSHA256
  }
}

public struct F02Handshake: Codable, Equatable, Sendable {
  public let runID: UUID
  public let nonce: String
  public let protocolMajor: Int
  public let protocolMinor: Int
  public let upstreamService: String
  public let upstreamPort: UInt32
  public let adapterCommit: String
  public let vminitDigest: String
  public let kernelSHA256: String
  public let features: [String]
}

public enum F02CompatibilityError: Error, CustomStringConvertible, Equatable {
  case invalidSchema(Int)
  case incompatibleProtocol(requested: Int, supported: Int)
  case incompatibleAdapter(String)
  case invalidDigest(field: String)

  public var description: String {
    switch self {
    case .invalidSchema(let version):
      return "unsupported compatibility manifest schema \(version)"
    case .incompatibleProtocol(let requested, let supported):
      return "incompatible Koala protocol major \(requested); supported major is \(supported)"
    case .incompatibleAdapter(let commit):
      return "incompatible Containerization adapter commit \(commit)"
    case .invalidDigest(let field):
      return "invalid or missing digest for \(field)"
    }
  }
}

public enum F02Compatibility {
  public static func negotiate(
    manifest: F02CompatibilityManifest,
    requestedMajor: Int = F02Constants.protocolMajor,
    runID: UUID = UUID(),
    nonce: String = UUID().uuidString.lowercased()
  ) throws -> F02Handshake {
    guard manifest.schemaVersion == 1 else {
      throw F02CompatibilityError.invalidSchema(manifest.schemaVersion)
    }
    guard requestedMajor == F02Constants.protocolMajor else {
      throw F02CompatibilityError.incompatibleProtocol(
        requested: requestedMajor,
        supported: F02Constants.protocolMajor
      )
    }
    guard manifest.adapterCommit == F02Constants.adapterCommit else {
      throw F02CompatibilityError.incompatibleAdapter(manifest.adapterCommit)
    }
    for (field, value) in [
      ("vminitDigest", manifest.vminitDigest),
      ("baseDigest", manifest.baseDigest),
      ("kernelSHA256", manifest.kernelSHA256),
      ("initSHA256", manifest.initSHA256),
      ("baseSHA256", manifest.baseSHA256),
      ("writableSHA256", manifest.writableSHA256),
    ] where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw F02CompatibilityError.invalidDigest(field: field)
    }
    return F02Handshake(
      runID: runID,
      nonce: nonce,
      protocolMajor: F02Constants.protocolMajor,
      protocolMinor: F02Constants.protocolMinor,
      upstreamService: F02Constants.upstreamService,
      upstreamPort: F02Constants.upstreamPort,
      adapterCommit: manifest.adapterCommit,
      vminitDigest: manifest.vminitDigest,
      kernelSHA256: manifest.kernelSHA256,
      features: F02Constants.requiredFeatures
    )
  }
}

public struct F02DeviceManifest: Codable, Equatable, Sendable {
  public let linuxDirectBoot: Bool
  public let blockDevices: [String]
  public let virtioSocket: Bool
  public let virtioConsole: Bool
  public let entropy: Bool
  public let traditionalMemoryBalloon: Bool
  public let networkDeviceCount: Int

  public init(blockDevices: [String] = ["init-read-only", "base-read-only", "overlay-read-write"]) {
    self.linuxDirectBoot = true
    self.blockDevices = blockDevices
    self.virtioSocket = true
    self.virtioConsole = true
    self.entropy = true
    self.traditionalMemoryBalloon = true
    self.networkDeviceCount = 0
  }
}
