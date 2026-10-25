// L10C: a writable disk's UUID is read from its superblock alone. The guest
// writes that disk, so nothing here parses the rest of it: a crafted
// superblock (inodes per group 0, which EXT4Reader divides by) still gives its
// UUID, a file without ext4's magic and a FIFO are refused, and none blocks.
import Foundation
import Testing
@testable import KoalaStorage

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l10c-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Writes `bytes` at `offset` in the file at `url`.
private func patch(_ url: URL, at offset: UInt64, _ bytes: [UInt8]) throws {
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: offset)
    try handle.write(contentsOf: Data(bytes))
}

@Test func aWritableDisksUUIDComesFromItsSuperblockAlone() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = root.appendingPathComponent("disk.ext4")
    try DiskFilesystem.format(disk, capacity: 128 * 1024 * 1024)
    let value = UUID()
    #expect(try DiskFilesystem.assignUniqueUUID(disk, value: value) == value.uuidString.lowercased())
    #expect(try DiskFilesystem.filesystemUUID(disk) == value.uuidString.lowercased())

    // What a guest could write: s_inodes_per_group (superblock offset 40) = 0
    // and s_blocks_per_group (32) = 0. Only the UUID is read.
    try patch(disk, at: 1024 + 32, [0, 0, 0, 0])
    try patch(disk, at: 1024 + 40, [0, 0, 0, 0])
    #expect(try DiskFilesystem.filesystemUUID(disk) == value.uuidString.lowercased())
    // No magic (superblock offset 56): not ext4.
    try patch(disk, at: 1024 + 56, [0, 0])
    #expect(throws: StorageError.self) { try DiskFilesystem.filesystemUUID(disk) }
    // Too short for a superblock.
    let short = root.appendingPathComponent("short")
    try Data(count: 1500).write(to: short)
    #expect(throws: StorageError.self) { try DiskFilesystem.filesystemUUID(short) }
}

@Test func aFIFOInADisksPlaceIsRefusedWithoutBlocking() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fifo = root.appendingPathComponent("disk.ext4")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let started = Date()
    #expect(throws: StorageError.self) { try DiskFilesystem.filesystemUUID(fifo) }
    #expect(Date().timeIntervalSince(started) < 2)
}
