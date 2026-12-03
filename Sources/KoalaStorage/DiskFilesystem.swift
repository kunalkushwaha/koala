import ContainerizationEXT4
import KoalaSystem
import Foundation
import KoalaCore
import SystemPackage

enum DiskFilesystem {
    static let minimumCapacity: Int64 = 128 * 1024 * 1024
    private static let uuidOffset: off_t = 1024 + 104
    private static let superblockMagicOffset = 56  // within the superblock: 0xEF53, little-endian
    private static let hasJournal: UInt32 = 0x4
    private static let sparseSuper2: UInt32 = 0x200
    private static let metadataChecksum: UInt32 = 0x400
    private static let needsRecovery: UInt32 = 0x4  // incompat
    private static let journalDevice: UInt32 = 0x8  // incompat
    private static let journalInode: UInt32 = 8
    private static let journalMagic: UInt32 = 0xC03B_3998
    private static let journalUUIDOffset: Int64 = 0x30  // within the JBD2 superblock

    static func createDirectory(_ url: URL) throws {
        var value = stat()
        if lstat(url.path, &value) == 0 {
            guard (value.st_mode & S_IFMT) == S_IFDIR, value.st_uid == geteuid() else {
                throw StorageError.unsafePath(url.path)
            }
        } else if errno != ENOENT { throw posix("inspect directory") }
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch { throw mapped(error, "create directory") }
        guard chmod(url.path, 0o700) == 0 else { throw posix("secure directory") }
    }

    /// C15: a journaled filesystem of exactly `capacity` bytes; the journal
    /// comes out of the usable space, and its zeros are released (holes)
    /// where the file system allows it, so a sparse copy of it allocates none
    /// of them.
    static func format(_ url: URL, capacity: Int64) throws {
        let journal = journalBytes(capacity: capacity)
        do {
            let formatter = try EXT4.Formatter(
                FilePath(url.path), minDiskSize: UInt64(capacity - journal),
                journal: EXT4.JournalConfig(size: UInt64(journal)))
            try formatter.close()
        } catch { throw mapped(error, "format ext4") }
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posix("open formatted disk") }
        defer { close(descriptor) }
        let extent = try cleanJournal(descriptor)
        // The JBD2 superblock is the journal's first block; the rest are zeros.
        // Releasing them only saves space: a file system that can't punch
        // holes keeps the zeros, and the disk is the same.
        _ = punchHole(descriptor, offset: (extent.block + 1) * extent.blockSize,
                      length: (extent.count - 1) * extent.blockSize)
    }

    /// C15: the journal's size for a disk of `capacity` bytes, as e2fsprogs
    /// sizes it: 1/64 of the disk, at least JBD2's minimum (1,024 blocks of
    /// 4 KiB), at most 128 MiB (1 GiB above 128 GiB).
    static func journalBytes(capacity: Int64) -> Int64 {
        let block: Int64 = 4096
        let maximum: Int64 = capacity > 128 << 30 ? 1 << 30 : 128 << 20
        return min(max(capacity / 64 / block * block, 1024 * block), maximum)
    }

    /// C15: where a template's internal journal is, after checking that it is
    /// clean (nothing to replay): its first block, its length in blocks and
    /// the block size. Read from the superblock's copy of the journal inode's
    /// extents (`s_jnl_blocks`) and the JBD2 superblock. Only Koala's own
    /// templates come here, never a disk a guest has written.
    static func cleanJournal(_ descriptor: Int32) throws -> (block: Int64, count: Int64, blockSize: Int64) {
        func refuse(_ reason: String) -> StorageError { .unsupportedFilesystem("journal: \(reason)") }
        let superblock = try read(descriptor, at: 1024, count: 1024)
        guard superblock[superblockMagicOffset] == 0x53, superblock[superblockMagicOffset + 1] == 0xef else {
            throw StorageError.unsupportedFilesystem("not ext4")
        }
        let logBlockSize = le32(superblock, 0x18)
        guard logBlockSize <= 2 else { throw refuse("block size") }
        let blockSize = Int64(1024) << Int64(logBlockSize)
        guard le32(superblock, 0x5C) & hasJournal != 0 else { throw refuse("none") }
        let incompat = le32(superblock, 0x60)
        guard incompat & needsRecovery == 0 else { throw refuse("needs recovery") }
        guard incompat & journalDevice == 0, le32(superblock, 0xE0) == journalInode,
              le32(superblock, 0xE4) == 0, superblock[0xD0..<0xE0].allSatisfy({ $0 == 0 }),
              superblock[0xFD] == 1 else {
            throw refuse("not internal")
        }
        let bytes = Int64(le32(superblock, 0x10C + 15 * 4)) << 32 | Int64(le32(superblock, 0x10C + 16 * 4))
        guard bytes > 0, bytes % blockSize == 0 else { throw refuse("size") }
        let count = bytes / blockSize
        // The journal inode's extents: one contiguous run, as the formatter
        // writes it (several extents of at most 32,768 blocks, inline or in
        // one leaf block).
        var leaf = Array(superblock[0x10C..<(0x10C + 60)])
        if le16(leaf, 6) == 1, le16(leaf, 0) == 0xF30A, le16(leaf, 2) == 1 {
            let block = Int64(le16(leaf, 20)) << 32 | Int64(le32(leaf, 16))
            leaf = try read(descriptor, at: block * blockSize, count: Int(blockSize))
        }
        let entries = Int(le16(leaf, 2))
        guard le16(leaf, 0) == 0xF30A, le16(leaf, 6) == 0, entries >= 1, 12 + entries * 12 <= leaf.count else {
            throw refuse("extents")
        }
        let start = Int64(le16(leaf, 18)) << 32 | Int64(le32(leaf, 20))
        var covered: Int64 = 0
        for index in 0..<entries {
            let entry = 12 + index * 12
            let logical = Int64(le32(leaf, entry)), length = Int64(le16(leaf, entry + 4))
            let physical = Int64(le16(leaf, entry + 6)) << 32 | Int64(le32(leaf, entry + 8))
            guard logical == covered, physical == start + logical, length > 0, length <= 32768 else {
                throw refuse("not contiguous")
            }
            covered += length
        }
        guard covered == count else { throw refuse("extents") }
        // JBD2's superblock (big-endian): v2, this length, and empty.
        let header = try read(descriptor, at: start * blockSize, count: 0x40)
        guard be32(header, 0) == journalMagic, be32(header, 4) == 4, be32(header, 0x0C) == UInt32(blockSize),
              be32(header, 0x10) == UInt32(count), be32(header, 0x1C) == 0 else {
            throw refuse("superblock")
        }
        // No journal checksums: they are seeded with the UUID rewritten here
        // (compat CHECKSUM, incompat CSUM_V2 and CSUM_V3).
        guard be32(header, 0x24) & 0x1 == 0, be32(header, 0x28) & 0x18 == 0 else {
            throw refuse("checksums")
        }
        return (start, count, blockSize)
    }

    /// L10C: the UUID from the ext4 superblock, read directly: 1 KiB at
    /// offset 1024, its magic checked. A writable disk's contents are the
    /// guest's, so no ext4 parser runs on them here (EXT4Reader walks the
    /// whole filesystem when it is made, and traps on some malformed fields).
    static func filesystemUUID(_ url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw StorageError.unsupportedFilesystem("open: errno \(errno)") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw StorageError.unsupportedFilesystem("not a regular file")
        }
        var block = [UInt8](repeating: 0, count: 1024)
        let count = block.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, 1024, 1024) }
        guard count == 1024 else { throw StorageError.unsupportedFilesystem("short superblock") }
        guard block[superblockMagicOffset] == 0x53, block[superblockMagicOffset + 1] == 0xef else {
            throw StorageError.unsupportedFilesystem("not ext4")
        }
        let start = Int(uuidOffset) - 1024
        return uuidString(Array(block[start..<(start + 16)]))
    }

    static func assignUniqueUUID(_ url: URL, value: UUID = UUID()) throws -> String {
        let block: EXT4.SuperBlock
        do { block = try EXT4.EXT4Reader(blockDevice: FilePath(url.path)).superBlock }
        catch { throw StorageError.unsupportedFilesystem("\(error)") }
        guard block.featureRoCompat & metadataChecksum == 0 else {
            throw StorageError.unsupportedFilesystem("metadata-checksummed template")
        }
        guard block.featureCompat & sparseSuper2 != 0,
              block.backupBgs.0 == 0, block.backupBgs.1 == 0 else {
            throw StorageError.unsupportedFilesystem("template has backup superblocks")
        }
        let raw = try uuidBytes(value)
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posix("open UUID target") }
        defer { close(descriptor) }
        // C15: a journal must be internal and clean; its own superblock
        // carries the same UUID, as a freshly formatted disk's does.
        var journalUUID: off_t?
        if block.featureCompat & hasJournal != 0 {
            let extent = try cleanJournal(descriptor)
            journalUUID = off_t(extent.block * extent.blockSize + journalUUIDOffset)
        }
        for offset in [uuidOffset] + (journalUUID.map { [$0] } ?? []) {
            let written = raw.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, raw.count, offset) }
            guard written == raw.count else { throw mappedPOSIX("write UUID") }
        }
        guard fsync(descriptor) == 0 else { throw mappedPOSIX("write UUID") }
        let observed = try filesystemUUID(url)
        guard observed.caseInsensitiveCompare(value.uuidString) == .orderedSame,
              try journalUUID.map({ try read(descriptor, at: Int64($0), count: 16) == raw }) ?? true else {
            throw StorageError.identityMismatch("filesystem UUID readback")
        }
        return observed.lowercased()
    }

    static func metrics(_ url: URL, expectedCapacity: Int64? = nil) throws -> DiskFileMetrics {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw mappedPOSIX("open disk") }
        defer { close(descriptor) }
        var pathInfo = stat(), fileInfo = stat()
        guard lstat(url.path, &pathInfo) == 0, fstat(descriptor, &fileInfo) == 0,
              (pathInfo.st_mode & S_IFMT) == S_IFREG,
              pathInfo.st_dev == fileInfo.st_dev, pathInfo.st_ino == fileInfo.st_ino,
              pathInfo.st_uid == geteuid(), (pathInfo.st_mode & 0o777) == 0o600 else {
            throw StorageError.unsafePath(url.path)
        }
        let logical = Int64(fileInfo.st_size)
        if let expectedCapacity, logical != expectedCapacity {
            throw StorageError.identityMismatch("logical capacity")
        }
        return DiskFileMetrics(
            fileIdentity: try identity(fileInfo, descriptor: descriptor), filesystemUUID: try filesystemUUID(url),
            logicalBytes: logical, allocatedBytes: Int64(fileInfo.st_blocks) * 512)
    }

    static func validateTemplate(_ url: URL, capacity: Int64) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw mappedPOSIX("open template") }
        defer { close(descriptor) }
        var value = stat()
        guard fstat(descriptor, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_uid == geteuid(), (value.st_mode & 0o777) == 0o400,
              Int64(value.st_size) == capacity else {
            throw StorageError.unsafePath(url.path)
        }
        _ = try filesystemUUID(url)
    }

    /// C64 (#521): `root` is the storage root; the file must be on its
    /// filesystem, and is matched without the recorded device number.
    static func acquireLease(_ url: URL, disk: DiskSnapshot, root: URL) throws -> DiskFileLease {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw StorageError.unsafePath(url.path) }
            throw mappedPOSIX("open disk lease")
        }
        var value = stat()
        let refusal: String?
        if fstat(descriptor, &value) != 0 || (value.st_mode & S_IFMT) != S_IFREG
            || value.st_uid != geteuid() {
            refusal = "it isn't a regular file Koala owns"
        } else if Int64(value.st_size) != disk.capacityBytes {
            refusal = "its size changed"
        } else if let observed = try? identity(value, descriptor: descriptor) {
            do {
                refusal = try disk.fileIdentity.map { try mismatch(observed, recorded: $0, root: root) }
                    ?? "it has no recorded identity"
            } catch { close(descriptor); throw error }
        } else {
            refusal = "its filesystem doesn't record creation times"
        }
        if let refusal {
            close(descriptor); throw StorageError.identityMismatch("\(label(disk)): \(refusal)")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); throw StorageError.diskBusy(disk.id)
        }
        return DiskFileLease(descriptor: descriptor, diskID: disk.id)
    }

    static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw mappedPOSIX("open directory") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw mappedPOSIX("sync directory") }
    }

    static func syncFile(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw mappedPOSIX("open file") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw mappedPOSIX("sync file") }
    }

    static func removeOwnedStagingFile(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if errno == ENOENT { return }
            throw mappedPOSIX("inspect staging file")
        }
        guard (value.st_mode & S_IFMT) == S_IFREG, value.st_uid == geteuid() else {
            throw StorageError.unsafePath(url.path)
        }
        guard unlink(url.path) == 0 else { throw mappedPOSIX("remove staging file") }
        try syncDirectory(url.deletingLastPathComponent())
    }

    static func ownedRegularFileExists(_ url: URL) throws -> Bool {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if errno == ENOENT { return false }
            throw mappedPOSIX("inspect disk path")
        }
        guard (value.st_mode & S_IFMT) == S_IFREG, value.st_uid == geteuid(),
              (value.st_mode & 0o777) == 0o600 else {
            throw StorageError.unsafePath(url.path)
        }
        return true
    }

    /// L01B1: on Linux the birth time comes from `statx`; a file system that
    /// does not record one is refused rather than identified by device and
    /// inode alone, because Linux reuses inode numbers at once.
    static func identity(_ value: stat, descriptor: Int32) throws -> String {
        guard let born = birthTime(descriptor, value) else {
            throw StorageError.unsupportedFilesystem("file birth time")
        }
        return "v1:\(value.st_dev):\(value.st_ino):\(born.seconds):\(born.nanoseconds)"
    }

    /// C64 (#521): why the file `observed` (an `identity` read now) isn't
    /// the disk recorded as `recorded`, or nil when it is.
    /// - The recorded device number is ignored: it isn't stable across boots
    ///   (macOS numbers APFS volumes in mount order; Linux's device-mapper and
    ///   NVMe numbers can move too).
    /// - The same version, inode and birth time (to the nanosecond) are
    ///   required.
    /// - The file must be on the storage root's filesystem, read now.
    static func mismatch(_ observed: String, recorded: String, root: URL) throws -> String? {
        guard sameFile(observed, as: recorded) else {
            return "it isn't the file Koala recorded (its inode or creation time changed)"
        }
        guard device(of: observed) == (try rootDevice(root)) else {
            return "it is on another filesystem than Koala's storage"
        }
        return nil
    }

    /// Two `v1` identities name the same file: inode and birth time equal,
    /// whatever their device numbers.
    static func sameFile(_ observed: String, as recorded: String) -> Bool {
        let a = observed.split(separator: ":", omittingEmptySubsequences: false)
        let b = recorded.split(separator: ":", omittingEmptySubsequences: false)
        guard a.count == 5, b.count == 5, a[0] == "v1", b[0] == "v1" else { return false }
        return a[2...] == b[2...]
    }

    /// The device field of a `v1` identity, as `identity` writes it.
    static func device(of identity: String) -> String? {
        let fields = identity.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0] == "v1" else { return nil }
        return String(fields[1])
    }

    /// The storage root's `st_dev`, formatted as `identity` formats a file's.
    static func rootDevice(_ root: URL) throws -> String {
        var value = stat()
        guard stat(root.path, &value) == 0 else { throw mappedPOSIX("inspect storage root") }
        return "\(value.st_dev)"
    }

    /// How a refusal names a disk.
    static func label(_ disk: DiskSnapshot) -> String {
        switch disk.kind {
        case .volume: "volume \(disk.name ?? "") (\(disk.id))"
        case .writable: "writable disk of VM \(disk.vmID ?? "") (\(disk.id))"
        }
    }

    static func mapped(_ error: Error, _ operation: String) -> StorageError {
        let ns = error as NSError
        if (error as? POSIXError)?.code == .ENOSPC
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) {
            return .hostSpaceExhausted
        }
        if let storage = error as? StorageError { return storage }
        return .filesystem("\(operation): \(error)")
    }

    static func mappedPOSIX(_ operation: String) -> StorageError {
        errno == ENOSPC ? .hostSpaceExhausted
            : .filesystem("\(operation): \(String(cString: strerror(errno)))")
    }

    private static func posix(_ operation: String) -> StorageError { mappedPOSIX(operation) }

    private static func read(_ descriptor: Int32, at offset: Int64, count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let got = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, off_t(offset)) }
        guard got == count else { throw StorageError.unsupportedFilesystem("short read") }
        return bytes
    }

    private static func le16(_ bytes: [UInt8], _ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
    private static func le32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(le16(bytes, at)) | UInt32(le16(bytes, at + 2)) << 16
    }
    private static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        bytes[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func uuidBytes(_ value: UUID) throws -> [UInt8] {
        let text = value.uuidString.replacingOccurrences(of: "-", with: "")
        var bytes: [UInt8] = [], index = text.startIndex
        for _ in 0..<16 {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else {
                throw StorageError.filesystem("encode filesystem UUID")
            }
            bytes.append(byte); index = next
        }
        return bytes
    }

    private static func uuidString(_ bytes: [UInt8]) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        var output = ""
        for (index, character) in hex.enumerated() {
            if [8, 12, 16, 20].contains(index) { output.append("-") }
            output.append(character)
        }
        return output
    }
}
