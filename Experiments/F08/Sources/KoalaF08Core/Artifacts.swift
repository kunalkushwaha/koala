import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import KoalaF02Core
import SystemPackage

public struct F08ArtifactBundle: Sendable {
  public let root: URL
  public let kernel: URL
  public let manifest: F08Manifest

  public var manifestURL: URL { root.appendingPathComponent("manifest.json") }

  public func disk(mib: Int) throws -> URL {
    guard let record = manifest.disks.first(where: { $0.diskMiB == mib }) else {
      throw F08Error.invalidArtifact("missing (mib) MiB disk candidate")
    }
    return root.appendingPathComponent(record.file)
  }

  public static func load(from root: URL, verifyLargeDisks: Bool = false) throws -> Self {
    let manifestURL = root.appendingPathComponent("manifest.json")
    let manifest = try JSONDecoder().decode(F08Manifest.self, from: Data(contentsOf: manifestURL))
    try F08Compatibility.validate(manifest: manifest)
    let bundle = F08ArtifactBundle(
      root: root,
      kernel: root.appendingPathComponent("vmlinux.container"),
      manifest: manifest
    )
    guard FileManager.default.fileExists(atPath: bundle.kernel.path) else {
      throw F08Error.invalidArtifact("missing vmlinux.container")
    }
    guard try F02Hash.sha256(bundle.kernel) == manifest.kernelSHA256 else {
      throw F08Error.invalidArtifact("kernel digest mismatch")
    }
    for disk in manifest.disks {
      let url = root.appendingPathComponent(disk.file)
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw F08Error.invalidArtifact("missing disk (disk.file)")
      }
      if verifyLargeDisks, try F02Hash.sha256(url) != disk.sha256 {
        throw F08Error.invalidArtifact("disk digest mismatch for (disk.file)")
      }
    }
    return bundle
  }
}

public enum F08ArtifactBuilder {
  public static func extractAgent(initBlock: URL, output: URL) throws {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let reader = try EXT4.EXT4Reader(blockDevice: FilePath(initBlock.path))
    for name in ["vminitd", "vmexec"] {
      let source = FilePath("/sbin/\(name)")
      let data = try reader.readFile(at: source)
      guard !data.isEmpty else { throw F08Error.invalidArtifact("empty \(source)") }
      let destination = output.appendingPathComponent(name)
      try data.write(to: destination, options: .atomic)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }
  }

  public static func prepare(
    root: URL,
    rootTar: URL,
    kernelSource: URL,
    agentDirectory: URL
  ) async throws -> F08ArtifactBundle {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let manifestURL = root.appendingPathComponent("manifest.json")
    if fm.fileExists(atPath: manifestURL.path) {
      return try F08ArtifactBundle.load(from: root)
    }
    let kernel = root.appendingPathComponent("vmlinux.container")
    try fm.copyItem(at: kernelSource, to: kernel)

    var disks: [F08DiskArtifact] = []
    for diskMiB in [8192, 12288] {
      let file = "root-\(diskMiB).ext4"
      let url = root.appendingPathComponent(file)
      let formatter = try EXT4.Formatter(
        FilePath(url.path), minDiskSize: UInt64(diskMiB) * 1024 * 1024,
        journal: .default
      )
      try await formatter.unpack(
        source: rootTar, format: .paxRestricted, compression: .none)
      // C23 (#284): `docker export` leaves /.dockerenv, and the guest's
      // systemd then skips its shutdown sync as a container's would.
      try formatter.unlink(path: FilePath("/.dockerenv"))
      try formatter.close()
      disks.append(
        F08DiskArtifact(diskMiB: diskMiB, file: file, sha256: try F02Hash.sha256(url)))
    }

    let packageReader = try EXT4.EXT4Reader(
      blockDevice: FilePath(root.appendingPathComponent("root-8192.ext4").path))
    let packageLock = try packageReader.readFile(
      at: FilePath("/usr/share/koala-package-lock.txt"))
    let packageLockURL = root.appendingPathComponent("package-lock.txt")
    try packageLock.write(to: packageLockURL, options: .atomic)

    let manifest = F08Manifest(
      catalogID: F08Compatibility.catalogID,
      ubuntuReference: "docker.io/library/ubuntu:24.04",
      ubuntuDigest: F08Compatibility.ubuntuDigest,
      systemdVersion: "255.4-1ubuntu8.17",
      dockerVersion: "5:29.8.2-1~ubuntu.24.04~noble",
      containerdVersion: "2.3.6-1~ubuntu.24.04~noble",
      buildxVersion: "0.37.1-1~ubuntu.24.04~noble",
      adapterCommit: F08Compatibility.adapterCommit,
      kernelSourceSHA256: F08Compatibility.kernelSourceSHA256,
      kernelConfigSHA256: F08Compatibility.kernelConfigSHA256,
      kernelSHA256: try F02Hash.sha256(kernel),
      vminitdSHA256: try F02Hash.sha256(agentDirectory.appendingPathComponent("vminitd")),
      vmexecSHA256: try F02Hash.sha256(agentDirectory.appendingPathComponent("vmexec")),
      rootTarSHA256: try F02Hash.sha256(rootTar),
      packageLockSHA256: try F02Hash.sha256(packageLockURL),
      disks: disks
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(manifest)
    data.append(0x0a)
    try data.write(to: manifestURL, options: .atomic)
    return try F08ArtifactBundle.load(from: root)
  }
}
