import Containerization
import ContainerizationEXT4
import ContainerizationOCI
import CryptoKit
import Foundation
import SystemPackage

public struct F02ArtifactBundle: Sendable {
  public let root: URL
  public let kernel: URL
  public let initBlock: URL
  public let baseBlock: URL
  public let writableBlock: URL
  public let manifest: F02CompatibilityManifest

  public init(
    root: URL,
    kernel: URL,
    initBlock: URL,
    baseBlock: URL,
    writableBlock: URL,
    manifest: F02CompatibilityManifest
  ) {
    self.root = root
    self.kernel = kernel
    self.initBlock = initBlock
    self.baseBlock = baseBlock
    self.writableBlock = writableBlock
    self.manifest = manifest
  }

  public static func load(from root: URL) throws -> F02ArtifactBundle {
    let manifestURL = root.appendingPathComponent("manifest.json")
    let manifest = try JSONDecoder().decode(
      F02CompatibilityManifest.self,
      from: Data(contentsOf: manifestURL)
    )
    let bundle = F02ArtifactBundle(
      root: root,
      kernel: root.appendingPathComponent("vmlinux.container"),
      initBlock: root.appendingPathComponent("init.ext4"),
      baseBlock: root.appendingPathComponent("base.ext4"),
      writableBlock: root.appendingPathComponent("writable.ext4"),
      manifest: manifest
    )
    try bundle.validateFiles()
    return bundle
  }

  public func validateFiles() throws {
    let expected = [
      (kernel, manifest.kernelSHA256),
      (initBlock, manifest.initSHA256),
      (baseBlock, manifest.baseSHA256),
      (writableBlock, manifest.writableSHA256),
    ]
    for (url, digest) in expected {
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw F02Error.invalidArtifact("missing artifact: \(url.path)")
      }
      let actual = try F02Hash.sha256(url)
      guard actual == digest else {
        throw F02Error.invalidArtifact(
          "artifact hash mismatch for \(url.lastPathComponent): expected \(digest), got \(actual)"
        )
      }
    }
    _ = try F02Compatibility.negotiate(manifest: manifest)
  }
}

public enum F02Hash {
  public static func sha256(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
      hasher.update(data: data)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

public enum F02ArtifactPreparer {
  // Pinned by digest (R01A); the tags were vminit:0.47.0 and alpine:3.20.
  public static let defaultVminit =
    "ghcr.io/apple/containerization/vminit@sha256:4c1836052eafcbc944c403fb23ded06562962d2402c9dcc651495a32300614df"
  public static let defaultBase =
    "ghcr.io/linuxcontainers/alpine@sha256:28a33e0390da2b341d05e53803c6766977039baedfc8a82a4910d5acc4755b66"

  public static func prepare(
    root: URL,
    kernelSource: URL,
    vminitReference: String = defaultVminit,
    baseReference: String = defaultBase
  ) async throws -> F02ArtifactBundle {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let manifestURL = root.appendingPathComponent("manifest.json")
    if fm.fileExists(atPath: manifestURL.path) {
      return try F02ArtifactBundle.load(from: root)
    }

    let outputURLs = [
      root.appendingPathComponent("vmlinux.container"),
      root.appendingPathComponent("init.ext4"),
      root.appendingPathComponent("base.ext4"),
      root.appendingPathComponent("writable.ext4"),
    ]
    guard outputURLs.allSatisfy({ !fm.fileExists(atPath: $0.path) }) else {
      throw F02Error.invalidArtifact(
        "partial F02 artifact directory exists without manifest.json; move it aside and retry"
      )
    }

    guard fm.fileExists(atPath: kernelSource.path) else {
      throw F02Error.invalidArtifact("kernel does not exist: \(kernelSource.path)")
    }
    try fm.copyItem(at: kernelSource, to: outputURLs[0])

    let storeRoot = root.appendingPathComponent("oci-store")
    let store = try ImageStore(path: storeRoot)
    let initImage = try await store.get(reference: vminitReference, pull: true)
    let baseImage = try await store.get(reference: baseReference, pull: true)

    _ = try await InitImage(image: initImage).initBlock(
      at: outputURLs[1],
      for: .linuxArm
    )
    let platform = Platform(arch: "arm64", os: "linux", variant: "v8")
    _ = try await EXT4Unpacker(
      capacityInBytes: 256 * 1024 * 1024,
      journal: .default
    ).unpack(baseImage, for: platform, at: outputURLs[2])

    let writable = try EXT4.Formatter(
      FilePath(outputURLs[3].path),
      minDiskSize: 128 * 1024 * 1024,
      journal: .default
    )
    try writable.close()

    let manifest = F02CompatibilityManifest(
      vminitReference: vminitReference,
      vminitDigest: initImage.digest,
      baseReference: baseReference,
      baseDigest: baseImage.digest,
      kernelSHA256: try F02Hash.sha256(outputURLs[0]),
      initSHA256: try F02Hash.sha256(outputURLs[1]),
      baseSHA256: try F02Hash.sha256(outputURLs[2]),
      writableSHA256: try F02Hash.sha256(outputURLs[3])
    )
    let data = try prettyJSON(manifest)
    let temporary = root.appendingPathComponent(".manifest.json.tmp")
    try data.write(to: temporary, options: .atomic)
    try fm.moveItem(at: temporary, to: manifestURL)
    return try F02ArtifactBundle.load(from: root)
  }

  public static func resetWritable(root: URL) throws -> F02ArtifactBundle {
    let existing = try JSONDecoder().decode(
      F02CompatibilityManifest.self,
      from: Data(contentsOf: root.appendingPathComponent("manifest.json"))
    )
    let writableURL = root.appendingPathComponent("writable.ext4")
    if FileManager.default.fileExists(atPath: writableURL.path) {
      try FileManager.default.removeItem(at: writableURL)
    }
    let writable = try EXT4.Formatter(
      FilePath(writableURL.path),
      minDiskSize: 128 * 1024 * 1024,
      journal: .default
    )
    try writable.close()
    let manifest = F02CompatibilityManifest(
      vminitReference: existing.vminitReference,
      vminitDigest: existing.vminitDigest,
      baseReference: existing.baseReference,
      baseDigest: existing.baseDigest,
      kernelSHA256: existing.kernelSHA256,
      initSHA256: existing.initSHA256,
      baseSHA256: existing.baseSHA256,
      writableSHA256: try F02Hash.sha256(writableURL)
    )
    try prettyJSON(manifest).write(
      to: root.appendingPathComponent("manifest.json"),
      options: .atomic
    )
    return try F02ArtifactBundle.load(from: root)
  }

  public static func prettyJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    var data = try encoder.encode(value)
    data.append(0x0a)
    return data
  }
}
