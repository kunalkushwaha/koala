import ContainerizationEXT4
import Foundation
import SystemPackage

public struct F02FilesystemIdentity: Equatable, Sendable {
  public let uuid: String
  public let journaled: Bool
  public let metadataChecksummed: Bool
  public let backupSuperblockGroups: [UInt32]
}

public enum F02Filesystem {
  private static let uuidOffset: UInt64 = 1024 + 104
  private static let hasJournal: UInt32 = 0x4
  private static let sparseSuper2: UInt32 = 0x200
  private static let metadataChecksum: UInt32 = 0x400

  public static func createBlank(
    at url: URL,
    capacityBytes: UInt64,
    journaled: Bool
  ) throws {
    let formatter = try EXT4.Formatter(
      FilePath(url.path),
      minDiskSize: capacityBytes,
      journal: journaled ? .default : nil
    )
    try formatter.close()
  }

  public static func inspect(_ url: URL) throws -> F02FilesystemIdentity {
    let superBlock = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).superBlock
    let bytes = withUnsafeBytes(of: superBlock.uuid) { Array($0.prefix(16)) }
    let backups = [superBlock.backupBgs.0, superBlock.backupBgs.1].filter { $0 != 0 }
    return F02FilesystemIdentity(
      uuid: uuidString(bytes),
      journaled: superBlock.featureCompat & hasJournal != 0,
      metadataChecksummed: superBlock.featureRoCompat & metadataChecksum != 0,
      backupSuperblockGroups: backups
    )
  }

  public static func assignUniqueIdentity(_ url: URL, uuid: UUID = UUID()) throws
    -> F02FilesystemIdentity
  {
    let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
    let superBlock = reader.superBlock
    guard superBlock.featureCompat & hasJournal == 0 else {
      throw F02Error.invalidArtifact("offline UUID mutation rejects journaled ext4")
    }
    guard superBlock.featureRoCompat & metadataChecksum == 0 else {
      throw F02Error.invalidArtifact("offline UUID mutation rejects metadata checksums")
    }
    guard superBlock.featureCompat & sparseSuper2 != 0,
      superBlock.backupBgs.0 == 0, superBlock.backupBgs.1 == 0
    else {
      throw F02Error.invalidArtifact("offline UUID mutation rejects backup superblocks")
    }

    let bytes = uuid.uuidString.replacingOccurrences(of: "-", with: "")
    var raw: [UInt8] = []
    raw.reserveCapacity(16)
    var index = bytes.startIndex
    for _ in 0..<16 {
      let next = bytes.index(index, offsetBy: 2)
      guard let byte = UInt8(bytes[index..<next], radix: 16) else {
        throw F02Error.assertion("UUID conversion failed")
      }
      raw.append(byte)
      index = next
    }
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: uuidOffset)
    try handle.write(contentsOf: raw)
    try handle.synchronize()

    let result = try inspect(url)
    guard result.uuid.caseInsensitiveCompare(uuid.uuidString) == .orderedSame else {
      throw F02Error.assertion("filesystem UUID readback mismatch")
    }
    return result
  }

  private static func uuidString(_ bytes: [UInt8]) -> String {
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    guard hex.count == 32 else { return hex }
    let points = [8, 12, 16, 20]
    var result = ""
    for (offset, character) in hex.enumerated() {
      if points.contains(offset) { result.append("-") }
      result.append(character)
    }
    return result
  }
}
