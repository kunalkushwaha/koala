import KoalaSystem
import Foundation

/// A requested host-directory share, as normalized by the VM spec.
public struct ShareGrantRequest: Codable, Equatable, Hashable, Sendable {
    public let source: String
    public let destination: String
    public let readOnly: Bool

    public init(source: String, destination: String, readOnly: Bool) {
        self.source = source; self.destination = destination; self.readOnly = readOnly
    }
}

/// The host identity authorized for one share of one spec generation.
public struct ShareGrantRecord: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let destination: String
    public let readOnly: Bool
    public let device: UInt64
    public let inode: UInt64
    public let ownerUID: UInt32
    public let mode: UInt16
    public let authorizedAt: String
    /// C64 (#521): the folder's birth time, `<seconds>:<nanoseconds>`. Nil
    /// for a grant recorded before state v13. `device` is kept for inspection
    /// but no longer compared across boots: it isn't stable.
    public let birth: String?

    public init(
        sourcePath: String, destination: String, readOnly: Bool, device: UInt64,
        inode: UInt64, ownerUID: UInt32, mode: UInt16, authorizedAt: String,
        birth: String? = nil
    ) {
        self.sourcePath = sourcePath; self.destination = destination
        self.readOnly = readOnly; self.device = device; self.inode = inode
        self.ownerUID = ownerUID; self.mode = mode; self.authorizedAt = authorizedAt
        self.birth = birth
    }

    /// C64 (#521): `current` (the folder opened now at this grant's path)
    /// is the folder this grant authorized: the same inode, and the same
    /// birth time when the grant recorded one. The device number is ignored.
    public func matches(inode current: UInt64, birth currentBirth: String?) -> Bool {
        current == inode && (birth == nil || currentBirth == birth)
    }

    public var request: ShareGrantRequest {
        ShareGrantRequest(source: sourcePath, destination: destination, readOnly: readOnly)
    }
}

/// Inspection view of a grant. Host shares are outside managed-disk accounting,
/// and a writable share is untrusted output that host tools may later follow.
public struct ShareGrantView: Codable, Equatable, Sendable {
    public let source: String
    public let destination: String
    public let access: String
    public let device: UInt64
    public let inode: UInt64
    public let ownerUID: UInt32
    public let mode: String
    public let diskAccounting: String
    public let hostTrust: String

    public init(_ record: ShareGrantRecord) {
        source = record.sourcePath; destination = record.destination
        access = record.readOnly ? "RO" : "RW"
        device = record.device; inode = record.inode; ownerUID = record.ownerUID
        mode = String(record.mode & 0o7777, radix: 8)
        diskAccounting = "excluded"
        hostTrust = record.readOnly ? "read-only" : "untrusted-output"
    }
}

public enum ShareGrantError: Error, Equatable, Sendable, CustomStringConvertible {
    case notCanonical(String)
    case notDirectory(String)
    case inaccessible(String)
    case unsafeWritable(String)
    case koalaRoot(String)
    case conflictingAlias(String)
    case identityChanged(String)
    case missingGrant(String)
    case noBirthTime(String)

    public var code: String { "GRANT_REQUIRED" }

    public var description: String {
        switch self {
        case .notCanonical(let path): "GRANT_REQUIRED: source is not canonical: \(path)"
        case .notDirectory(let path): "GRANT_REQUIRED: source is not a directory: \(path)"
        case .inaccessible(let path): "GRANT_REQUIRED: source is not accessible: \(path)"
        case .unsafeWritable(let path):
            "GRANT_REQUIRED: writable source must be user-owned and not group/other writable: \(path)"
        case .koalaRoot(let path): "GRANT_REQUIRED: source overlaps Koala state: \(path)"
        case .conflictingAlias(let path):
            "GRANT_REQUIRED: source aliases another share with different access: \(path)"
        case .identityChanged(let path): "GRANT_REQUIRED: source identity changed: \(path)"
        case .missingGrant(let path): "GRANT_REQUIRED: no recorded grant: \(path)"
        case .noBirthTime(let path): "GRANT_REQUIRED: source filesystem has no birth time: \(path)"
        }
    }

    /// C32: what a person reads when `koala create` fails, with the fix
    /// where there is one.
    public var reason: String {
        switch self {
        case .notCanonical(let path): "the shared folder's path isn't its real path (a link or ..): \(path)"
        case .notDirectory(let path): "the shared path isn't a folder: \(path)"
        case .inaccessible(let path): "Koala can't open the shared folder: \(path)"
        case .unsafeWritable(let path):
            "a writable shared folder must be yours alone; other users can write to \(path). "
                + "Share it read-only, or make it yours. Fix: chmod go-w \(path)"
        case .koalaRoot(let path): "the shared folder overlaps Koala's own storage: \(path)"
        case .conflictingAlias(let path): "the same folder is shared twice with different access: \(path)"
        case .identityChanged(let path): "the shared folder was replaced after it was approved: \(path)"
        case .missingGrant(let path): "the shared folder was never approved: \(path)"
        case .noBirthTime(let path):
            "the shared folder's filesystem doesn't record when the folder was created, "
                + "so Koala can't recognise it later. Share a folder on another filesystem: \(path)"
        }
    }

    /// A `ManagerError.grantRequired` detail, without its code prefix.
    public static func reason(of detail: String) -> String {
        detail.hasPrefix("GRANT_REQUIRED: ") ? String(detail.dropFirst("GRANT_REQUIRED: ".count)) : detail
    }
}

/// An opened, verified share source. The descriptor stays open while held.
public final class OpenedShareGrant: @unchecked Sendable {
    public let record: ShareGrantRecord
    public let descriptor: Int32
    private let lock = NSLock()
    private var closed = false

    init(record: ShareGrantRecord, descriptor: Int32) {
        self.record = record; self.descriptor = descriptor
    }

    public func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            LibC.close(descriptor)
        }
    }

    deinit { close() }
}

public enum ShareGrantAuthorizer {
    /// Authorizes every share for a new spec generation, closing all descriptors.
    public static func authorize(
        _ shares: [ShareGrantRequest], koalaRoots: [URL],
        userID: uid_t = getuid(), at timestamp: String
    ) throws -> [ShareGrantRecord] {
        let roots = koalaRoots.map(canonicalRoot)
        var records: [ShareGrantRecord] = []
        for share in shares {
            let opened = try open(share, userID: userID, authorizedAt: timestamp)
            defer { opened.close() }
            let source = opened.record.sourcePath
            // C64 (#521): the birth time, with the inode, recognises the
            // folder after a reboot changes its device number.
            guard opened.record.birth != nil else { throw ShareGrantError.noBirthTime(source) }
            for root in roots where overlaps(source, root) {
                throw ShareGrantError.koalaRoot(source)
            }
            if records.contains(where: {
                $0.device == opened.record.device && $0.inode == opened.record.inode
                    && $0.readOnly != opened.record.readOnly
            }) {
                throw ShareGrantError.conflictingAlias(source)
            }
            records.append(opened.record)
        }
        return records
    }

    /// Reopens recorded sources and requires the same identity with access no
    /// broader than authorized. The caller holds the returned descriptors.
    public static func revalidate(
        _ records: [ShareGrantRecord], userID: uid_t = getuid()
    ) throws -> [OpenedShareGrant] {
        var opened: [OpenedShareGrant] = []
        do {
            for record in records {
                let current = try open(
                    record.request, userID: userID, authorizedAt: record.authorizedAt)
                opened.append(current)
                // C64 (#521): `open` required the recorded canonical path;
                // the device number isn't compared, as it changes across boots.
                guard record.matches(inode: current.record.inode, birth: current.record.birth),
                      current.record.ownerUID == record.ownerUID else {
                    throw ShareGrantError.identityChanged(record.sourcePath)
                }
                let broadened = current.record.mode & ~record.mode & 0o7777
                guard broadened & 0o077 == 0 else {
                    throw ShareGrantError.identityChanged(record.sourcePath)
                }
            }
            return opened
        } catch {
            for grant in opened { grant.close() }
            throw error
        }
    }

    private static func open(
        _ share: ShareGrantRequest, userID: uid_t, authorizedAt: String
    ) throws -> OpenedShareGrant {
        let source = share.source
        let descriptor = LibC.open(source, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let failure = errno
            var link = stat()
            // O_DIRECTORY|O_NOFOLLOW reports a final symlink as ENOTDIR.
            if lstat(source, &link) == 0, link.st_mode & S_IFMT == S_IFLNK {
                throw ShareGrantError.notCanonical(source)
            }
            switch failure {
            case ENOTDIR: throw ShareGrantError.notDirectory(source)
            case ELOOP: throw ShareGrantError.notCanonical(source)
            case EACCES, EPERM: throw ShareGrantError.inaccessible(source)
            default: throw ShareGrantError.notCanonical(source)
            }
        }
        do {
            guard canonicalPath(descriptor) == source else {
                throw ShareGrantError.notCanonical(source)
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                throw ShareGrantError.inaccessible(source)
            }
            guard status.st_mode & S_IFMT == S_IFDIR else {
                throw ShareGrantError.notDirectory(source)
            }
            var pathStatus = stat()
            guard faccessat(AT_FDCWD, source, R_OK | X_OK, AT_SYMLINK_NOFOLLOW) == 0,
                  lstat(source, &pathStatus) == 0,
                  pathStatus.st_dev == status.st_dev, pathStatus.st_ino == status.st_ino else {
                throw ShareGrantError.inaccessible(source)
            }
            if !share.readOnly {
                guard status.st_uid == userID, status.st_mode & S_IWUSR != 0,
                      status.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
                    throw ShareGrantError.unsafeWritable(source)
                }
            }
            return OpenedShareGrant(
                record: ShareGrantRecord(
                    sourcePath: source, destination: share.destination,
                    readOnly: share.readOnly, device: deviceNumber(status.st_dev),
                    inode: UInt64(status.st_ino), ownerUID: status.st_uid,
                    mode: UInt16(status.st_mode), authorizedAt: authorizedAt,
                    birth: birthTime(descriptor, status).map { "\($0.seconds):\($0.nanoseconds)" }),
                descriptor: descriptor)
        } catch {
            LibC.close(descriptor)
            throw error
        }
    }

    static func canonicalPath(_ descriptor: Int32) -> String? {
        descriptorPath(descriptor)
    }

    /// Resolves a Koala root to its on-disk path, or its nearest existing
    /// ancestor plus the remaining components, so aliases still compare.
    static func canonicalRoot(_ root: URL) -> String {
        var existing = root.standardizedFileURL
        var suffix: [String] = []
        while true {
            let descriptor = LibC.open(existing.path, O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                defer { LibC.close(descriptor) }
                if let path = canonicalPath(descriptor) {
                    return suffix.reversed().reduce(path) { $0 + "/" + $1 }
                }
            }
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { return root.standardizedFileURL.path }
            suffix.append(existing.lastPathComponent)
            existing = parent
        }
    }

    /// True when either path equals or contains the other, compared
    /// component-wise and case-insensitively.
    static func overlaps(_ first: String, _ second: String) -> Bool {
        let a = components(first), b = components(second)
        let shared = min(a.count, b.count)
        return Array(a.prefix(shared)) == Array(b.prefix(shared))
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/").map { $0.lowercased() }
    }
}
