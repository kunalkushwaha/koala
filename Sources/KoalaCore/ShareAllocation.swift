import KoalaSystem
import Foundation

/// Allocation measured inside a writable share. Shares are outside managed-disk
/// accounting, so this is reported separately from a VM's private `diskMiB`.
public struct ShareAllocation: Codable, Equatable, Sendable {
    public let allocatedBytes: Int64
    public let regularFiles: Int
    public let directories: Int
    /// Symlinks are counted, never followed: guest-created links are untrusted.
    public let symbolicLinks: Int
    public let otherEntries: Int
    /// Entries on another device (mount points) are not entered.
    public let crossDeviceSkipped: Int
    public let truncated: Bool
}

public enum ShareAllocationError: Error, Equatable, Sendable {
    case rootUnavailable(String)
}

/// Descriptor-relative, no-follow traversal of a share for host inspection.
/// It never opens anything through a symlink and never leaves the share's
/// device, so a guest-created link cannot redirect it outside the grant.
public enum ShareAllocationScanner {
    public static func scan(
        _ record: ShareGrantRecord, maximumEntries: Int = 1_000_000, maximumDepth: Int = 256
    ) throws -> ShareAllocation {
        let root = open(record.sourcePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw ShareAllocationError.rootUnavailable(record.sourcePath) }
        var status = stat()
        // C64 (#521): the grant's folder by inode and birth time; the
        // recorded device number isn't stable across boots.
        guard fstat(root, &status) == 0,
              record.matches(
                  inode: UInt64(status.st_ino),
                  birth: birthTime(root, status).map { "\($0.seconds):\($0.nanoseconds)" }) else {
            close(root)
            throw ShareAllocationError.rootUnavailable(record.sourcePath)
        }
        var walker = Walker(
            device: status.st_dev, maximumEntries: maximumEntries, maximumDepth: maximumDepth)
        walker.allocated += Int64(status.st_blocks) * 512
        walker.directories += 1
        walker.walk(directory: root, depth: 0)
        return ShareAllocation(
            allocatedBytes: walker.allocated, regularFiles: walker.files,
            directories: walker.directories, symbolicLinks: walker.links,
            otherEntries: walker.other, crossDeviceSkipped: walker.crossDevice,
            truncated: walker.truncated)
    }

    private struct Walker {
        let device: dev_t
        let maximumEntries: Int
        let maximumDepth: Int
        var allocated: Int64 = 0
        var files = 0, directories = 0, links = 0, other = 0, crossDevice = 0
        var entries = 0
        var truncated = false

        /// Takes ownership of `directory` and closes it.
        mutating func walk(directory: Int32, depth: Int) {
            guard let stream = fdopendir(directory) else { close(directory); return }
            defer { closedir(stream) }
            while let entry = readdir(stream) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                    String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                }
                if name == "." || name == ".." { continue }
                entries += 1
                guard entries <= maximumEntries else { truncated = true; return }
                var status = stat()
                guard fstatat(dirfd(stream), name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                    other += 1; continue
                }
                guard status.st_dev == device else { crossDevice += 1; continue }
                switch status.st_mode & S_IFMT {
                case S_IFLNK:
                    links += 1
                case S_IFREG:
                    files += 1
                    allocated += Int64(status.st_blocks) * 512
                case S_IFDIR:
                    directories += 1
                    allocated += Int64(status.st_blocks) * 512
                    guard depth + 1 < maximumDepth else { truncated = true; continue }
                    let child = openat(
                        dirfd(stream), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { other += 1; continue }
                    var opened = stat()
                    guard fstat(child, &opened) == 0, opened.st_dev == status.st_dev,
                          opened.st_ino == status.st_ino else {
                        close(child); other += 1; continue
                    }
                    walk(directory: child, depth: depth + 1)
                    if truncated { return }
                default:
                    other += 1
                }
            }
        }
    }
}

/// What `inspect` reports for one share: the grant, and for writable shares
/// the measured allocation, which never counts toward the VM's `diskMiB`.
public struct ShareInspectionView: Codable, Equatable, Sendable {
    public let grant: ShareGrantView
    public let allocation: ShareAllocation?
    public let countsTowardDiskLimit: Bool
    public let allocationError: String?

    public static func inspect(_ record: ShareGrantRecord) -> ShareInspectionView {
        guard !record.readOnly else {
            return ShareInspectionView(
                grant: ShareGrantView(record), allocation: nil,
                countsTowardDiskLimit: false, allocationError: nil)
        }
        do {
            return ShareInspectionView(
                grant: ShareGrantView(record), allocation: try ShareAllocationScanner.scan(record),
                countsTowardDiskLimit: false, allocationError: nil)
        } catch {
            return ShareInspectionView(
                grant: ShareGrantView(record), allocation: nil,
                countsTowardDiskLimit: false, allocationError: "SHARE_UNAVAILABLE")
        }
    }
}
