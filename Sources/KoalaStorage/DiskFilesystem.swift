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

    static func format(_ url: URL, capacity: Int64) throws {
        do {
            let formatter = try EXT4.Formatter(
                FilePath(url.path), minDiskSize: UInt64(capacity), journal: nil)
            try formatter.close()
        } catch { throw mapped(error, "format ext4") }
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
        guard block.featureCompat & hasJournal == 0 else {
            throw StorageError.unsupportedFilesystem("journaled template")
        }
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
        let written = raw.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, raw.count, uuidOffset) }
        guard written == raw.count, fsync(descriptor) == 0 else { throw mappedPOSIX("write UUID") }
        let observed = try filesystemUUID(url)
        guard observed.caseInsensitiveCompare(value.uuidString) == .orderedSame else {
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

    static func acquireLease(_ url: URL, disk: DiskSnapshot) throws -> DiskFileLease {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw StorageError.unsafePath(url.path) }
            throw mappedPOSIX("open disk lease")
        }
        var value = stat()
        guard fstat(descriptor, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_uid == geteuid(), Int64(value.st_size) == disk.capacityBytes,
              (try? identity(value, descriptor: descriptor)) == disk.fileIdentity else {
            close(descriptor); throw StorageError.identityMismatch(disk.id)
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
