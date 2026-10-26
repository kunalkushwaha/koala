import KoalaSystem
import Foundation
import KoalaCore

public struct WritableDiskTemplateBinding: Equatable, Sendable {
    public let digest: String
    public let url: URL
    public let identity: DiskDescriptorIdentity

    public init(digest: String, url: URL, identity: DiskDescriptorIdentity) {
        self.digest = digest; self.url = url.standardizedFileURL
        self.identity = identity
    }
}

public enum StorageError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidIdentifier
    case invalidName
    case invalidCapacity
    case unsafePath(String)
    case identityMismatch(String)
    case diskBusy(String)
    case hostSpaceExhausted
    case unsupportedFilesystem(String)
    case filesystem(String)

    public var description: String {
        switch self {
        case .invalidIdentifier: "storage identifier must be a canonical lowercase UUID"
        case .invalidName: "volume name must contain 1 to 63 lowercase letters, digits, or dashes"
        case .invalidCapacity: "disk capacity must be 4-KiB aligned and at least 128 MiB"
        case .unsafePath(let value): "unsafe storage path: \(value)"
        case .identityMismatch(let value): "disk identity mismatch: \(value)"
        case .diskBusy(let value): "disk is already in use: \(value)"
        case .hostSpaceExhausted: "host filesystem has no space for disk preparation"
        case .unsupportedFilesystem(let value): "unsupported ext4 template: \(value)"
        case .filesystem(let value): "storage filesystem failure: \(value)"
        }
    }
}

public enum DiskCreationStrategy: String, Codable, Sendable {
    case clone, sparseCopy = "sparse-copy", format
    /// A replayed request found the identical disk already ready.
    case existing
}

public enum StorageCheckpoint: String, Codable, Sendable {
    case intentRecorded = "disk-intent-recorded"
    case staged = "disk-staged"
    case published = "disk-published"
    case ready = "disk-ready"
    case deleteIntentRecorded = "disk-delete-intent-recorded"
    case trashed = "disk-trashed"
    case deleted = "disk-deleted"
}

public enum StorageFaultPoint: String, Codable, Sendable {
    case clone
    case uuidUpdate = "uuid-update"
    case publish
    case unlink
}

public struct DiskFileMetrics: Codable, Equatable, Sendable {
    public let fileIdentity: String
    public let filesystemUUID: String
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
}

public struct ManagedDiskResult: Codable, Equatable, Sendable {
    public let disk: DiskSnapshot
    public let metrics: DiskFileMetrics
    public let strategy: DiskCreationStrategy
}

public struct VolumeView: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let state: DiskState
    public let capacityBytes: Int64
    public let logicalBytes: Int64?
    public let allocatedBytes: Int64?
    public let filesystemUUID: String?
    public let attachments: [DiskAttachmentSnapshot]
    public let leased: Bool
}

public struct VolumeList: Codable, Equatable, Sendable {
    public let items: [VolumeView]
    public let nextCursor: String?
    public init(items: [VolumeView]) { self.items = items; self.nextCursor = nil }
}

public final class DiskFileLease: @unchecked Sendable {
    public let descriptor: Int32
    public let diskID: String

    init(descriptor: Int32, diskID: String) {
        self.descriptor = descriptor; self.diskID = diskID
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

public struct DiskDescriptorIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let sizeBytes: Int64
    /// L07A: the inode change time on Linux (nil on Darwin), carried into the
    /// worker's launch plan with the rest of the identity.
    public let changeNanoseconds: Int64?

    public init(device: UInt64, inode: UInt64, sizeBytes: Int64, changeNanoseconds: Int64? = nil) {
        self.device = device
        self.inode = inode
        self.sizeBytes = sizeBytes
        self.changeNanoseconds = changeNanoseconds
    }
}

public final class WritableDiskLaunchBinding: @unchecked Sendable {
    public let disk: DiskSnapshot
    public let url: URL
    public let identity: DiskDescriptorIdentity
    public let lease: DiskFileLease

    init(
        disk: DiskSnapshot, url: URL, identity: DiskDescriptorIdentity,
        lease: DiskFileLease
    ) {
        self.disk = disk
        self.url = url
        self.identity = identity
        self.lease = lease
    }
}

public final class VolumeDiskLaunchBinding: @unchecked Sendable {
    public let disk: DiskSnapshot
    public let destination: String
    public let readOnly: Bool
    public let url: URL
    public let identity: DiskDescriptorIdentity
    public let lease: DiskFileLease

    init(
        disk: DiskSnapshot, destination: String, readOnly: Bool,
        url: URL, identity: DiskDescriptorIdentity, lease: DiskFileLease
    ) {
        self.disk = disk; self.destination = destination; self.readOnly = readOnly
        self.url = url; self.identity = identity; self.lease = lease
    }
}
