import Darwin
import Foundation
import KoalaCore

public actor DiskStorageService {
    public static let builderVersion = "containerization-0.47.0+koala-c05.1"
    public static let formatVersion = "ext4-blank-v1"
    public typealias CheckpointHandler = @Sendable (StorageCheckpoint) -> Void
    public typealias FaultHandler = @Sendable (StorageFaultPoint) throws -> Void

    public let root: URL
    private let state: StateStore
    private let templates: URL
    private let vms: URL
    private let volumes: URL
    private let staging: URL
    private let trash: URL
    private let checkpointHandler: CheckpointHandler?
    private let faultHandler: FaultHandler?

    public init(
        root: URL, state: StateStore, checkpointHandler: CheckpointHandler? = nil,
        faultHandler: FaultHandler? = nil
    ) throws {
        self.root = root.standardizedFileURL; self.state = state
        self.templates = self.root.appendingPathComponent("templates", isDirectory: true)
        self.vms = self.root.appendingPathComponent("vms", isDirectory: true)
        self.volumes = self.root.appendingPathComponent("volumes", isDirectory: true)
        self.staging = self.root.appendingPathComponent("staging", isDirectory: true)
        self.trash = self.root.appendingPathComponent("trash", isDirectory: true)
        self.checkpointHandler = checkpointHandler
        self.faultHandler = faultHandler
        for directory in [self.root, templates, vms, volumes, staging, trash] {
            try DiskFilesystem.createDirectory(directory)
        }
    }

    public func createVolume(
        id: String, name: String, capacityBytes: Int64, operationID: String
    ) async throws -> ManagedDiskResult {
        try validate(id: id, name: name, capacity: capacityBytes, operationID: operationID)
        let path = "volumes/\(id)/data.ext4"
        let request = DiskCreation(
            id: id, kind: .volume, name: name, relativePath: path,
            capacityBytes: capacityBytes)
        if (try? await state.disk(id: id)) == nil {
            _ = try await state.beginDiskPreparation(
                request, operationID: operationID, ownerInstanceID: state.managerID,
                createdAt: Self.timestamp())
            try await checkpoint(operationID, .intentRecorded); checkpointHandler?(.intentRecorded)
        }
        return try await resumePreparation(id: id)
    }

    public func createWritableDisk(
        id: String, vmID: String, capacityBytes: Int64, operationID: String
    ) async throws -> ManagedDiskResult {
        try validate(id: id, name: nil, capacity: capacityBytes, operationID: operationID)
        let request = DiskCreation(
            id: id, kind: .writable, vmID: vmID,
            relativePath: "vms/\(vmID)/writable.ext4", capacityBytes: capacityBytes)
        if (try? await state.disk(id: id)) == nil {
            _ = try await state.beginDiskPreparation(
                request, operationID: operationID, ownerInstanceID: state.managerID,
                createdAt: Self.timestamp())
            try await checkpoint(operationID, .intentRecorded); checkpointHandler?(.intentRecorded)
        }
        return try await resumePreparation(id: id)
    }

    public func deleteVolume(id: String, operationID: String) async throws {
        try await deleteDisk(id: id, operationID: operationID, kind: .volume)
    }

    public func deleteWritableDisk(id: String, operationID: String) async throws {
        try await deleteDisk(id: id, operationID: operationID, kind: .writable)
    }

    public func cleanupWritableDisk(id: String, operationID: String) async throws {
        try validateOperationID(operationID)
        var disk = try await state.disk(id: id)
        guard disk.kind == .writable, let vmID = disk.vmID,
              disk.relativePath == "vms/\(vmID)/writable.ext4" else {
            throw StorageError.unsafePath("writable disk identity")
        }
        if disk.state == .preparing {
            guard let preparationOperationID = disk.operationID else {
                throw StorageError.identityMismatch("preparation operation")
            }
            let final = root.appendingPathComponent(disk.relativePath)
            let stageDirectory = staging.appendingPathComponent(
                preparationOperationID, isDirectory: true)
            let stage = stageDirectory.appendingPathComponent("\(disk.id).ext4")
            let finalExists = try DiskFilesystem.ownedRegularFileExists(final)
            let stageExists = try DiskFilesystem.ownedRegularFileExists(stage)
            guard !(finalExists && stageExists) else {
                throw StorageError.identityMismatch("ambiguous writable preparation")
            }
            if !finalExists && !stageExists {
                let preparation = try await state.operation(id: preparationOperationID)
                guard ![
                    StorageCheckpoint.staged.rawValue,
                    StorageCheckpoint.published.rawValue,
                    StorageCheckpoint.ready.rawValue,
                ].contains(preparation.checkpoint) else {
                    throw StorageError.identityMismatch(
                        "materialized writable disk disappeared")
                }
                _ = try await state.discardUnmaterializedWritableDisk(
                    id: id, preparationOperationID: preparationOperationID,
                    completedAt: Self.timestamp())
                return
            }
            if stageExists {
                _ = try DiskFilesystem.metrics(
                    stage, expectedCapacity: disk.capacityBytes)
                try DiskFilesystem.createDirectory(final.deletingLastPathComponent())
                guard renamex_np(stage.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw DiskFilesystem.mappedPOSIX(
                        "adopt staged writable disk for cleanup")
                }
                try DiskFilesystem.syncDirectory(final.deletingLastPathComponent())
                try DiskFilesystem.syncDirectory(stageDirectory)
            }
            let metrics = try DiskFilesystem.metrics(
                final, expectedCapacity: disk.capacityBytes)
            disk = try await state.finishDiskPreparation(
                id: disk.id, fileIdentity: metrics.fileIdentity,
                completedAt: Self.timestamp())
            try? FileManager.default.removeItem(at: stageDirectory)
        }
        guard disk.state == .ready || disk.state == .deleting || disk.state == .deleted else {
            throw StorageError.filesystem("writable disk is not cleanup-ready")
        }
        try await deleteWritableDisk(id: id, operationID: operationID)
    }

    private func deleteDisk(
        id: String, operationID: String, kind: DiskKind
    ) async throws {
        try validateOperationID(operationID)
        var disk = try await state.disk(id: id)
        var fileLease: DiskFileLease?
        if disk.state == .ready {
            fileLease = try DiskFilesystem.acquireLease(
                root.appendingPathComponent(disk.relativePath), disk: disk)
            if kind == .volume {
                disk = try await state.beginDiskDeletion(
                    id: id, operationID: operationID, ownerInstanceID: state.managerID,
                    createdAt: Self.timestamp())
            } else {
                disk = try await state.beginWritableDiskDeletion(
                    id: id, operationID: operationID, ownerInstanceID: state.managerID,
                    createdAt: Self.timestamp())
            }
            try await checkpoint(operationID, .deleteIntentRecorded)
            checkpointHandler?(.deleteIntentRecorded)
        }
        guard disk.state == .deleting else {
            if disk.state == .deleted { return }
            throw StorageError.filesystem("volume is not deletable")
        }
        try await resumeDeletion(disk, fileLease: fileLease)
    }

    public func reconcile() async throws {
        for disk in try await state.disks(includeDeleted: false) {
            switch disk.state {
            case .preparing: _ = try await resumePreparation(id: disk.id)
            case .deleting: try await resumeDeletion(disk, fileLease: nil)
            case .ready, .deleted: break
            }
        }
    }

    public func attachVolume(
        id: String, vmID: String, destination: String, readOnly: Bool
    ) async throws {
        try await state.attachDisk(
            diskID: id, vmID: vmID, destination: destination, readOnly: readOnly)
    }

    public func detachVolume(id: String, vmID: String) async throws {
        try await state.detachDisk(diskID: id, vmID: vmID)
    }

    public func volumesView() async throws -> VolumeList {
        var values: [VolumeView] = []
        for disk in try await state.disks() where disk.kind == .volume {
            let metrics: DiskFileMetrics?
            if disk.state == .ready {
                metrics = try DiskFilesystem.metrics(
                    root.appendingPathComponent(disk.relativePath),
                    expectedCapacity: disk.capacityBytes)
            } else { metrics = nil }
            values.append(VolumeView(
                id: disk.id, name: disk.name ?? "", state: disk.state,
                capacityBytes: disk.capacityBytes, logicalBytes: metrics?.logicalBytes,
                allocatedBytes: metrics?.allocatedBytes, filesystemUUID: metrics?.filesystemUUID,
                attachments: disk.attachments, leased: disk.liveLeaseCount > 0))
        }
        return VolumeList(items: values.sorted { $0.name < $1.name })
    }

    public func acquireFileLease(diskID: String) async throws -> DiskFileLease {
        let disk = try await state.disk(id: diskID)
        guard disk.state == .ready, disk.fileIdentity != nil else {
            throw StorageError.diskBusy(diskID)
        }
        return try DiskFilesystem.acquireLease(
            root.appendingPathComponent(disk.relativePath), disk: disk)
    }

    public func acquireWritableLaunchBinding(
        vmID: String, runID: String
    ) async throws -> WritableDiskLaunchBinding {
        let candidates = try await state.disks().filter {
            $0.kind == .writable && $0.vmID == vmID && $0.state != .deleted
        }
        guard candidates.count == 1, let disk = candidates.first,
              disk.state == .ready, disk.fileIdentity != nil else {
            throw StorageError.diskBusy(vmID)
        }
        guard try await state.hasLiveDiskLease(runID: runID, diskID: disk.id) else {
            throw StorageError.diskBusy(disk.id)
        }
        let url = root.appendingPathComponent(disk.relativePath).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else {
            throw StorageError.unsafePath("writable disk escaped storage root")
        }
        let lease = try DiskFilesystem.acquireLease(url, disk: disk)
        var value = stat()
        guard fstat(lease.descriptor, &value) == 0,
              (value.st_mode & S_IFMT) == S_IFREG,
              Int64(value.st_size) == disk.capacityBytes else {
            throw StorageError.identityMismatch(disk.id)
        }
        return WritableDiskLaunchBinding(
            disk: disk, url: url,
            identity: DiskDescriptorIdentity(
                device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
                sizeBytes: Int64(value.st_size)),
            lease: lease)
    }

    private func resumePreparation(id: String) async throws -> ManagedDiskResult {
        let disk = try await state.disk(id: id)
        guard disk.state == .preparing, let operationID = disk.operationID else {
            throw StorageError.filesystem("disk preparation has no operation lease")
        }
        let final = root.appendingPathComponent(disk.relativePath)
        try DiskFilesystem.createDirectory(final.deletingLastPathComponent())
        let stageDirectory = staging.appendingPathComponent(operationID, isDirectory: true)
        try DiskFilesystem.createDirectory(stageDirectory)
        let stage = stageDirectory.appendingPathComponent("\(id).ext4")
        let strategy: DiskCreationStrategy
        if FileManager.default.fileExists(atPath: final.path) {
            strategy = .clone
        } else {
            let operation = try await state.operation(id: operationID)
            if FileManager.default.fileExists(atPath: stage.path),
               operation.checkpoint != StorageCheckpoint.staged.rawValue {
                try DiskFilesystem.removeOwnedStagingFile(stage)
            }
            if !FileManager.default.fileExists(atPath: stage.path) {
                strategy = try prepareStage(stage, capacity: disk.capacityBytes)
                try await checkpoint(operationID, .staged); checkpointHandler?(.staged)
            } else {
                _ = try DiskFilesystem.metrics(stage, expectedCapacity: disk.capacityBytes)
                strategy = .clone
            }
            try faultHandler?(.publish)
            if renamex_np(stage.path, final.path, UInt32(RENAME_EXCL)) != 0,
               errno != EEXIST {
                throw DiskFilesystem.mappedPOSIX("publish disk")
            }
            try DiskFilesystem.syncDirectory(final.deletingLastPathComponent())
            try await checkpoint(operationID, .published); checkpointHandler?(.published)
        }
        let metrics = try DiskFilesystem.metrics(final, expectedCapacity: disk.capacityBytes)
        let snapshot = try await state.finishDiskPreparation(
            id: id, fileIdentity: metrics.fileIdentity, completedAt: Self.timestamp())
        try await checkpoint(operationID, .ready); checkpointHandler?(.ready)
        try? FileManager.default.removeItem(at: stageDirectory)
        return ManagedDiskResult(disk: snapshot, metrics: metrics, strategy: strategy)
    }

    private func resumeDeletion(
        _ input: DiskSnapshot, fileLease existingLease: DiskFileLease?
    ) async throws {
        let disk = try await state.disk(id: input.id)
        guard disk.state == .deleting, let operationID = disk.operationID,
              let identity = disk.fileIdentity else {
            throw StorageError.filesystem("disk deletion has no operation lease or identity")
        }
        let final = root.appendingPathComponent(disk.relativePath)
        let trashDirectory = trash.appendingPathComponent(operationID, isDirectory: true)
        try DiskFilesystem.createDirectory(trashDirectory)
        let discarded = trashDirectory.appendingPathComponent("\(disk.id).ext4")
        let fileLease: DiskFileLease?
        if let existingLease { fileLease = existingLease }
        else if FileManager.default.fileExists(atPath: final.path) {
            fileLease = try DiskFilesystem.acquireLease(final, disk: disk)
        } else if FileManager.default.fileExists(atPath: discarded.path) {
            fileLease = try DiskFilesystem.acquireLease(discarded, disk: disk)
        } else { fileLease = nil }
        if FileManager.default.fileExists(atPath: final.path) {
            let observed = try DiskFilesystem.metrics(final, expectedCapacity: disk.capacityBytes)
            guard observed.fileIdentity == identity else {
                throw StorageError.identityMismatch(disk.id)
            }
            guard renamex_np(final.path, discarded.path, UInt32(RENAME_EXCL)) == 0 else {
                throw DiskFilesystem.mappedPOSIX("move disk to trash")
            }
            try DiskFilesystem.syncDirectory(final.deletingLastPathComponent())
            try DiskFilesystem.syncDirectory(trashDirectory)
            try await checkpoint(operationID, .trashed); checkpointHandler?(.trashed)
        }
        if !FileManager.default.fileExists(atPath: final.path),
           !FileManager.default.fileExists(atPath: discarded.path),
           try await state.operation(id: operationID).checkpoint != StorageCheckpoint.trashed.rawValue {
            throw StorageError.identityMismatch("disk disappeared before trash checkpoint")
        }
        if FileManager.default.fileExists(atPath: discarded.path) {
            let observed = try DiskFilesystem.metrics(discarded, expectedCapacity: disk.capacityBytes)
            guard observed.fileIdentity == identity else {
                throw StorageError.identityMismatch(disk.id)
            }
            try faultHandler?(.unlink)
            guard unlink(discarded.path) == 0 else { throw DiskFilesystem.mappedPOSIX("unlink disk") }
            try DiskFilesystem.syncDirectory(trashDirectory)
        }
        _ = try await state.finishDiskDeletion(id: disk.id, completedAt: Self.timestamp())
        try await checkpoint(operationID, .deleted); checkpointHandler?(.deleted)
        try? FileManager.default.removeItem(at: trashDirectory)
        _ = fileLease
    }

    private func prepareStage(_ stage: URL, capacity: Int64) throws -> DiskCreationStrategy {
        let versionKey = Self.builderVersion.replacingOccurrences(of: "+", with: "_")
        let template = templates.appendingPathComponent(
            "\(capacity)-\(versionKey)-\(Self.formatVersion).ext4")
        try ensureTemplate(template, capacity: capacity)
        try faultHandler?(.clone)
        if clonefile(template.path, stage.path, 0) == 0 {
            guard chmod(stage.path, 0o600) == 0 else { throw DiskFilesystem.mappedPOSIX("secure clone") }
            try faultHandler?(.uuidUpdate)
            _ = try DiskFilesystem.assignUniqueUUID(stage)
            try DiskFilesystem.syncFile(stage); return .clone
        }
        guard errno == ENOTSUP || errno == EXDEV else { throw DiskFilesystem.mappedPOSIX("clone disk") }
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_DATA_SPARSE)
        if copyfile(template.path, stage.path, nil, flags) == 0 {
            guard chmod(stage.path, 0o600) == 0 else { throw DiskFilesystem.mappedPOSIX("secure copy") }
            try faultHandler?(.uuidUpdate)
            _ = try DiskFilesystem.assignUniqueUUID(stage)
            try DiskFilesystem.syncFile(stage); return .sparseCopy
        }
        try? FileManager.default.removeItem(at: stage)
        try DiskFilesystem.format(stage, capacity: capacity)
        guard chmod(stage.path, 0o600) == 0 else { throw DiskFilesystem.mappedPOSIX("secure format") }
        try DiskFilesystem.syncFile(stage); return .format
    }

    private func ensureTemplate(_ template: URL, capacity: Int64) throws {
        if FileManager.default.fileExists(atPath: template.path) {
            try DiskFilesystem.validateTemplate(template, capacity: capacity)
            return
        }
        let temporary = templates.appendingPathComponent(".template-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try DiskFilesystem.format(temporary, capacity: capacity)
        guard chmod(temporary.path, 0o600) == 0 else { throw DiskFilesystem.mappedPOSIX("secure template") }
        _ = try DiskFilesystem.assignUniqueUUID(temporary)
        guard chmod(temporary.path, 0o400) == 0 else { throw DiskFilesystem.mappedPOSIX("seal template") }
        if link(temporary.path, template.path) != 0 && errno != EEXIST {
            throw DiskFilesystem.mappedPOSIX("publish template")
        }
        try DiskFilesystem.syncDirectory(templates)
        try DiskFilesystem.validateTemplate(template, capacity: capacity)
    }

    private func checkpoint(_ operationID: String, _ value: StorageCheckpoint) async throws {
        try await state.advanceOperation(id: operationID, state: .running, checkpoint: value.rawValue)
    }

    private func validate(
        id: String, name: String?, capacity: Int64, operationID: String
    ) throws {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else {
            throw StorageError.invalidIdentifier
        }
        if let name {
            let allowed = name.count <= 63 && !name.isEmpty
                && name.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" }
            guard allowed, name.first != "-", name.last != "-" else { throw StorageError.invalidName }
        }
        guard capacity >= DiskFilesystem.minimumCapacity, capacity % 4096 == 0 else {
            throw StorageError.invalidCapacity
        }
        try validateOperationID(operationID)
    }

    private func validateOperationID(_ value: String) throws {
        guard !value.isEmpty, value.count <= 128,
              value.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90)
                      || ($0 >= 97 && $0 <= 122) || $0 == 45
              }) else { throw StorageError.invalidIdentifier }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
