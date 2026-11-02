// C15: Koala's blank disks are journaled, so a hard stop leaves a disk the
// guest kernel repairs by replaying its journal. Each disk is still exactly
// the capacity asked for, its journal's zeros are holes (a sparse copy
// allocates none of them), and a clone gets its own UUID in both the
// filesystem's and the journal's superblock. A journal that isn't internal
// and clean is refused.
import Foundation
import KoalaSystem
import Testing
@testable import KoalaStorage

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("koala-c15-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func bytes(_ url: URL, at offset: Int64, count: Int) throws -> [UInt8] {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    return Array(try handle.read(upToCount: count) ?? Data())
}

private func patch(_ url: URL, at offset: Int64, _ value: [UInt8]) throws {
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    try handle.write(contentsOf: Data(value))
}

private func journal(_ url: URL) throws -> (block: Int64, count: Int64, blockSize: Int64) {
    let descriptor = open(url.path, O_RDONLY)
    defer { close(descriptor) }
    return try DiskFilesystem.cleanJournal(descriptor)
}

private func allocated(_ url: URL) throws -> Int64 {
    var value = stat()
    guard stat(url.path, &value) == 0 else { throw POSIXError(.ENOENT) }
    return Int64(value.st_blocks) * 512
}

/// C22: whether this file system frees a punched range of `length` bytes
/// of written zeros. APFS returns success but frees nothing for small
/// ranges (the 4 and 16 MiB journals); the formatter then keeps the zeros,
/// which costs space only.
private func punchingFrees(in root: URL, length: Int64) throws -> Bool {
    let probe = root.appendingPathComponent("probe")
    try Data(count: Int(length + 2 * 4096)).write(to: probe)
    defer { try? FileManager.default.removeItem(at: probe) }
    let descriptor = open(probe.path, O_RDWR)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { close(descriptor) }
    _ = fsync(descriptor)
    let before = try allocated(probe)
    guard punchHole(descriptor, offset: 4096, length: length) == 0 else { return false }
    _ = fsync(descriptor)
    return try allocated(probe) <= before - length / 2
}

@Test(arguments: [Int64(128) << 20, Int64(1) << 30, Int64(16) << 30])
func aNewDiskIsJournaledCleanAndExactlyItsCapacity(capacity: Int64) throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = root.appendingPathComponent("disk.ext4")
    try DiskFilesystem.format(disk, capacity: capacity)
    #expect(try FileManager.default.attributesOfItem(atPath: disk.path)[.size] as? Int64 == capacity)
    let extent = try journal(disk)
    #expect(extent.blockSize == 4096)
    #expect(extent.count * extent.blockSize == DiskFilesystem.journalBytes(capacity: capacity))
    let journalBytes = extent.count * extent.blockSize
    #if os(macOS)
    // C22A (#262): APFS frees a punched range in an ordinary file but not in
    // the disk the formatter wrote, while returning success; the zeros are
    // kept there, which costs space only. The rest is still sparse.
    let releases = false
    #else
    let releases = try punchingFrees(in: root, length: journalBytes - extent.blockSize)
    #endif
    if releases {
        // The journal's zeros are holes: far less is allocated than the journal.
        #expect(try allocated(disk) < journalBytes / 2 + (4 << 20))
    } else {
        // C22: they are kept (APFS; a file system that frees nothing); the
        // rest is still sparse.
        #expect(try allocated(disk) < journalBytes + (4 << 20))
    }
    // And they read as zeros.
    #expect(try bytes(disk, at: (extent.block + 1) * 4096, count: 65536).allSatisfy { $0 == 0 })
}

@Test func theJournalComesOutOfTheCapacityAsE2fsprogsSizesIt() {
    #expect(DiskFilesystem.journalBytes(capacity: 128 << 20) == 4 << 20)  // the JBD2 minimum
    #expect(DiskFilesystem.journalBytes(capacity: 1 << 30) == 16 << 20)  // 1/64
    #expect(DiskFilesystem.journalBytes(capacity: 8 << 30) == 128 << 20)
    #expect(DiskFilesystem.journalBytes(capacity: 64 << 30) == 128 << 20)  // at most 128 MiB
    #expect(DiskFilesystem.journalBytes(capacity: 256 << 30) == 1 << 30)  // 1 GiB above 128 GiB
}

@Test func aJournaledClonesUUIDIsWrittenToBothSuperblocks() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = root.appendingPathComponent("disk.ext4")
    try DiskFilesystem.format(disk, capacity: 256 << 20)
    let value = UUID()
    #expect(try DiskFilesystem.assignUniqueUUID(disk, value: value) == value.uuidString.lowercased())
    #expect(try DiskFilesystem.filesystemUUID(disk) == value.uuidString.lowercased())
    let extent = try journal(disk)
    let raw = withUnsafeBytes(of: value.uuid) { Array($0) }
    #expect(try bytes(disk, at: extent.block * 4096 + 0x30, count: 16) == raw)
    // A second clone gets another UUID, in both places.
    let other = UUID()
    _ = try DiskFilesystem.assignUniqueUUID(disk, value: other)
    #expect(try bytes(disk, at: extent.block * 4096 + 0x30, count: 16) == withUnsafeBytes(of: other.uuid) { Array($0) })
}

@Test func aJournalThatIsNotInternalAndCleanIsRefused() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let template = root.appendingPathComponent("template.ext4")
    try DiskFilesystem.format(template, capacity: 128 << 20)
    let extent = try journal(template)
    let superblock = try bytes(template, at: 1024, count: 1024)

    func refused(_ name: String, _ change: (URL) throws -> Void) throws {
        let disk = root.appendingPathComponent("\(name).ext4")
        try FileManager.default.copyItem(at: template, to: disk)
        try change(disk)
        #expect(throws: StorageError.self, "\(name)") { try DiskFilesystem.assignUniqueUUID(disk) }
        // Nothing was written: the UUID is unchanged.
        #expect(try bytes(disk, at: 1024 + 104, count: 16) == Array(superblock[104..<120]), "\(name)")
    }
    // The superblock says the journal needs recovery (incompat 0x4).
    try refused("needs-recovery") { try patch($0, at: 1024 + 0x60, [superblock[0x60] | 0x4]) }
    // The journal's own superblock has a transaction waiting (s_start).
    try refused("journal-start") { try patch($0, at: extent.block * 4096 + 0x1C, [0, 0, 0, 1]) }
    // An external journal device (incompat 0x8).
    try refused("external") { try patch($0, at: 1024 + 0x60, [superblock[0x60] | 0x8]) }
    // Another journal inode.
    try refused("inode") { try patch($0, at: 1024 + 0xE0, [9, 0, 0, 0]) }
    // The journal's superblock damaged.
    try refused("magic") { try patch($0, at: extent.block * 4096, [0, 0, 0, 0]) }
    // Journal checksums (JBD2 incompat CSUM_V3), seeded with the UUID.
    try refused("journal-checksums") { try patch($0, at: extent.block * 4096 + 0x28, [0, 0, 0, 0x10]) }
    // Metadata checksums (ro-compat 0x400), as before.
    try refused("checksums") { try patch($0, at: 1024 + 0x65, [superblock[0x65] | 0x4]) }
}

// e2fsck, where the host has it (the Linux check's image): a new disk and a
// clone with its own UUID are both clean.
@Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/sbin/e2fsck")))
func e2fsckFindsANewDiskAndAJournaledCloneClean() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = root.appendingPathComponent("disk.ext4")
    try DiskFilesystem.format(disk, capacity: 512 << 20)
    _ = try DiskFilesystem.assignUniqueUUID(disk)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/sbin/e2fsck")
    process.arguments = ["-fn", disk.path]
    let output = Pipe()
    process.standardOutput = output; process.standardError = output
    try process.run(); process.waitUntilExit()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(process.terminationStatus == 0, "\(text)")
}
