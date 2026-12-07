import KoalaSystem
import Crypto
import Foundation
import KoalaCore

public actor DiskStorageService {
    public static let builderVersion = "containerization-0.47.0+koala-c05.1"
    public static let formatVersion = "ext4-journal-v2"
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
        return try await resumePreparation(id: id, template: nil)
    }

    public func createWritableDisk(
        id: String, vmID: String, capacityBytes: Int64, operationID: String
    ) async throws -> ManagedDiskResult {
        try await createWritableDiskInternal(
            id: id, vmID: vmID, capacityBytes: capacityBytes,
            operationID: operationID, template: nil)
    }

    public func createWritableDisk(
        id: String, vmID: String, capacityBytes: Int64, operationID: String,
        template: WritableDiskTemplateBinding
    ) async throws -> ManagedDiskResult {
        try await createWritableDiskInternal(
            id: id, vmID: vmID, capacityBytes: capacityBytes,
            operationID: operationID, template: template)
    }

    private func createWritableDiskInternal(
        id: String, vmID: String, capacityBytes: Int64, operationID: String,
        template: WritableDiskTemplateBinding?
    ) async throws -> ManagedDiskResult {
        try validate(id: id, name: nil, capacity: capacityBytes, operationID: operationID)
        let request = DiskCreation(
            id: id, kind: .writable, vmID: vmID,
            relativePath: "vms/\(vmID)/writable.ext4", capacityBytes: capacityBytes)
        guard let existing = try? await state.disk(id: id) else {
            _ = try await state.beginDiskPreparation(
                request, operationID: operationID, ownerInstanceID: state.managerID,
                createdAt: Self.timestamp())
            try await checkpoint(operationID, .intentRecorded); checkpointHandler?(.intentRecorded)
            return try await resumePreparation(id: id, template: template)
        }
        guard existing.state == .ready else {
            return try await resumePreparation(id: id, template: template)
        }
        // Orchestration replays every stage while a job runs; an identical,
        // ready disk is returned unchanged rather than re-prepared.
        guard existing.kind == .writable, existing.vmID == vmID,
              existing.relativePath == request.relativePath,
              existing.capacityBytes == capacityBytes,
              let recorded = existing.fileIdentity else {
            throw StorageError.identityMismatch("writable disk replay \(id)")
        }
        let metrics = try DiskFilesystem.metrics(
            root.appendingPathComponent(existing.relativePath),
            expectedCapacity: capacityBytes)
        if let refusal = try DiskFilesystem.mismatch(metrics.fileIdentity, recorded: recorded, root: root) {
            throw StorageError.identityMismatch("writable disk replay file \(id): \(refusal)")
        }
        return ManagedDiskResult(disk: existing, metrics: metrics, strategy: .existing)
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
                guard renameNoReplace(stage.path, final.path) == 0 else {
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
        var alreadyGone = false
        if disk.state == .ready {
            let path = root.appendingPathComponent(disk.relativePath)
            // C61 (#488): nothing at the disk's path, not even a link, means
            // its file is already gone, so there is nothing to delete; the
            // deletion is recorded rather than refused forever. Anything at
            // the path still goes through the identity check below.
            var info = stat()
            if lstat(path.path, &info) != 0 && errno == ENOENT {
                alreadyGone = true
            } else {
                fileLease = try DiskFilesystem.acquireLease(path, disk: disk, root: root)
            }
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
            if alreadyGone {
                // As if moved to the trash: nothing is left at the path.
                try await checkpoint(operationID, .trashed); checkpointHandler?(.trashed)
                ManagerLog.write("disk \(disk.id)'s file \(disk.relativePath) was already gone; its deletion is recorded")
            }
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
            case .preparing:
                do { _ = try await resumePreparation(id: disk.id, template: nil) }
                catch let error as StorageError {
                    if case .diskBusy = error,
                       try await catalogTemplateDigest(disk) != nil {
                        continue
                    }
                    throw error
                }
            case .deleting: try await resumeDeletion(disk, fileLease: nil)
            case .ready, .deleted: break
            }
        }
        try await removeUnusedVMDirectories()
    }

    /// C59 (#480): a deleted VM's `vms/ID` folder, empty once its writable
    /// disk is gone. `rmdir` removes only an empty directory, so a folder
    /// with anything left in it stays.
    private func removeVMDirectory(of disk: DiskSnapshot) {
        let parts = disk.relativePath.split(separator: "/")
        guard parts.count == 3, parts[0] == "vms" else { return }
        _ = rmdir(vms.appendingPathComponent(String(parts[1]), isDirectory: true).path)
    }

    /// C59 (#480): at start, the empty `vms/ID` folders no live disk uses,
    /// left by deletions before C59.
    private func removeUnusedVMDirectories() async throws {
        let used = Set(try await state.disks(includeDeleted: false).compactMap { disk -> String? in
            let parts = disk.relativePath.split(separator: "/")
            return parts.count == 3 && parts[0] == "vms" ? String(parts[1]) : nil
        })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: vms.path)) ?? []
        for name in names where !used.contains(name) {
            let path = vms.appendingPathComponent(name).path
            // Not a link: attributesOfItem doesn't follow one.
            guard (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType)
                    == .typeDirectory else { continue }
            _ = rmdir(path)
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

    /// W17A: a ready disk's logical size and the blocks allocated to its
    /// file, for `koala stats`. Only reads metadata (`lstat`): never opens the
    /// file a running VM writes. Nil for a disk that isn't a regular file of
    /// this user under the storage root.
    public nonisolated func usage(of disk: DiskSnapshot) -> (logicalBytes: Int64, allocatedBytes: Int64)? {
        guard disk.state == .ready, !disk.relativePath.hasPrefix("/"),
              !disk.relativePath.split(separator: "/").contains("..") else { return nil }
        var info = stat()
        guard lstat(root.appendingPathComponent(disk.relativePath).path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else { return nil }
        return (Int64(info.st_size), Int64(info.st_blocks) * 512)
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
            root.appendingPathComponent(disk.relativePath), disk: disk, root: root)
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
        let lease = try DiskFilesystem.acquireLease(url, disk: disk, root: root)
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
                sizeBytes: Int64(value.st_size), changeNanoseconds: replacementStamp(value)),
            lease: lease)
    }

    public func acquireVolumeLaunchBindings(
        vmID: String, runID: String
    ) async throws -> [VolumeDiskLaunchBinding] {
        let disks = try await state.disks(includeDeleted: false)
        var bindings: [VolumeDiskLaunchBinding] = []
        for disk in disks where disk.kind == .volume {
            let attachments = disk.attachments.filter { $0.vmID == vmID }
            guard attachments.count <= 1 else {
                throw StorageError.identityMismatch("volume attachment")
            }
            guard let attachment = attachments.first else { continue }
            guard disk.state == .ready, disk.fileIdentity != nil,
                  disk.relativePath == "volumes/\(disk.id)/data.ext4",
                  try await state.hasLiveDiskLease(
                      runID: runID, diskID: disk.id) else {
                throw StorageError.diskBusy(disk.id)
            }
            let url = root.appendingPathComponent(disk.relativePath).standardizedFileURL
            guard url.path.hasPrefix(root.path + "/") else {
                throw StorageError.unsafePath("volume escaped storage root")
            }
            let lease = try DiskFilesystem.acquireLease(url, disk: disk, root: root)
            var value = stat()
            guard fstat(lease.descriptor, &value) == 0,
                  (value.st_mode & S_IFMT) == S_IFREG,
                  Int64(value.st_size) == disk.capacityBytes else {
                throw StorageError.identityMismatch(disk.id)
            }
            bindings.append(VolumeDiskLaunchBinding(
                disk: disk, destination: attachment.destination,
                readOnly: attachment.readOnly, url: url,
                identity: DiskDescriptorIdentity(
                    device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
                    sizeBytes: Int64(value.st_size), changeNanoseconds: replacementStamp(value)),
                lease: lease))
        }
        return bindings.sorted { $0.destination < $1.destination }
    }

    private func resumePreparation(
        id: String, template: WritableDiskTemplateBinding?
    ) async throws -> ManagedDiskResult {
        let disk = try await state.disk(id: id)
        guard disk.state == .preparing, let operationID = disk.operationID else {
            throw StorageError.filesystem("disk preparation has no operation lease")
        }
        let final = root.appendingPathComponent(disk.relativePath)
        try DiskFilesystem.createDirectory(final.deletingLastPathComponent())
        let stageDirectory = staging.appendingPathComponent(operationID, isDirectory: true)
        try DiskFilesystem.createDirectory(stageDirectory)
        let stage = stageDirectory.appendingPathComponent("\(id).ext4")
        let catalogDigest = try await catalogTemplateDigest(disk)
        if let template {
            guard catalogDigest == template.digest else {
                throw StorageError.identityMismatch("catalog template digest")
            }
        }
        let strategy: DiskCreationStrategy
        if FileManager.default.fileExists(atPath: final.path) {
            if let catalogDigest,
               try Self.fileDigest(final) != catalogDigest {
                throw StorageError.identityMismatch("published catalog root digest")
            }
            strategy = .clone
        } else {
            let operation = try await state.operation(id: operationID)
            if FileManager.default.fileExists(atPath: stage.path),
               operation.checkpoint != StorageCheckpoint.staged.rawValue {
                try DiskFilesystem.removeOwnedStagingFile(stage)
            }
            if !FileManager.default.fileExists(atPath: stage.path) {
                if let template {
                    strategy = try prepareTemplateStage(
                        stage, capacity: disk.capacityBytes, template: template)
                } else if catalogDigest != nil {
                    throw StorageError.diskBusy("verified catalog template required")
                } else {
                    strategy = try prepareStage(stage, capacity: disk.capacityBytes)
                }
                try await checkpoint(operationID, .staged); checkpointHandler?(.staged)
            } else {
                _ = try DiskFilesystem.metrics(stage, expectedCapacity: disk.capacityBytes)
                if let catalogDigest,
                   try Self.fileDigest(stage) != catalogDigest {
                    throw StorageError.identityMismatch("staged catalog root digest")
                }
                strategy = .clone
            }
            try faultHandler?(.publish)
            if renameNoReplace(stage.path, final.path) != 0,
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

    private func catalogTemplateDigest(_ disk: DiskSnapshot) async throws -> String? {
        guard disk.kind == .writable, let vmID = disk.vmID else { return nil }
        let spec = try await state.currentSpec(vmID: vmID)
        let matches = try await state.artifactReferences(
            ownerKind: .vmSpec, ownerID: "\(vmID):\(spec.generation)")
            .filter { $0.kind == "catalog-root-ext4" }
        guard matches.count <= 1 else {
            throw StorageError.identityMismatch("catalog root reference")
        }
        return matches.first?.digest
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
            fileLease = try DiskFilesystem.acquireLease(final, disk: disk, root: root)
        } else if FileManager.default.fileExists(atPath: discarded.path) {
            fileLease = try DiskFilesystem.acquireLease(discarded, disk: disk, root: root)
        } else { fileLease = nil }
        if FileManager.default.fileExists(atPath: final.path) {
            let observed = try DiskFilesystem.metrics(final, expectedCapacity: disk.capacityBytes)
            if let refusal = try DiskFilesystem.mismatch(observed.fileIdentity, recorded: identity, root: root) {
                throw StorageError.identityMismatch("\(DiskFilesystem.label(disk)): \(refusal)")
            }
            guard renameNoReplace(final.path, discarded.path) == 0 else {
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
            if let refusal = try DiskFilesystem.mismatch(observed.fileIdentity, recorded: identity, root: root) {
                throw StorageError.identityMismatch("\(DiskFilesystem.label(disk)): \(refusal)")
            }
            try faultHandler?(.unlink)
            guard unlink(discarded.path) == 0 else { throw DiskFilesystem.mappedPOSIX("unlink disk") }
            try DiskFilesystem.syncDirectory(trashDirectory)
        }
        _ = try await state.finishDiskDeletion(id: disk.id, completedAt: Self.timestamp())
        try await checkpoint(operationID, .deleted); checkpointHandler?(.deleted)
        try? FileManager.default.removeItem(at: trashDirectory)
        removeVMDirectory(of: disk)
        _ = fileLease
    }

    private func prepareStage(_ stage: URL, capacity: Int64) throws -> DiskCreationStrategy {
        let versionKey = Self.builderVersion.replacingOccurrences(of: "+", with: "_")
        let template = templates.appendingPathComponent(
            "\(capacity)-\(versionKey)-\(Self.formatVersion).ext4")
        try ensureTemplate(template, capacity: capacity)
        try faultHandler?(.clone)
        if cloneFile(template.path, stage.path) == 0 {
            guard chmod(stage.path, 0o600) == 0 else { throw DiskFilesystem.mappedPOSIX("secure clone") }
            try faultHandler?(.uuidUpdate)
            _ = try DiskFilesystem.assignUniqueUUID(stage)
            try DiskFilesystem.syncFile(stage); return .clone
        }
        guard errno == ENOTSUP || errno == EXDEV else { throw DiskFilesystem.mappedPOSIX("clone disk") }
        if sparseCopy(template.path, stage.path) == 0 {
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

    private func prepareTemplateStage(
        _ stage: URL, capacity: Int64, template: WritableDiskTemplateBinding
    ) throws -> DiskCreationStrategy {
        guard template.url.path.hasPrefix("/"),
              template.digest.hasPrefix("sha256:"), template.digest.count == 71,
              template.digest.dropFirst(7).utf8.allSatisfy({
                  (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
              }) else {
            throw StorageError.unsafePath("catalog template binding")
        }
        let descriptor = open(template.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DiskFilesystem.mappedPOSIX("open catalog template") }
        defer { close(descriptor) }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == geteuid(), before.st_mode & 0o077 == 0,
              UInt64(before.st_dev) == template.identity.device,
              UInt64(before.st_ino) == template.identity.inode,
              Int64(before.st_size) == template.identity.sizeBytes,
              Int64(before.st_size) == capacity else {
            throw StorageError.identityMismatch("catalog template identity")
        }
        try faultHandler?(.clone)
        let destinationDirectory = open(
            stage.deletingLastPathComponent().path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard destinationDirectory >= 0 else {
            throw DiskFilesystem.mappedPOSIX("open catalog staging directory")
        }
        defer { close(destinationDirectory) }
        let strategy: DiskCreationStrategy
        if cloneFile(descriptor, intoDirectory: destinationDirectory, named: stage.lastPathComponent) == 0 {
            strategy = .clone
        } else {
            guard errno == ENOTSUP || errno == EXDEV else {
                throw DiskFilesystem.mappedPOSIX("clone catalog template")
            }
            let output = openat(
                destinationDirectory, stage.lastPathComponent,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else {
                throw DiskFilesystem.mappedPOSIX("create catalog template copy")
            }
            defer { close(output) }
            guard sparseCopy(descriptor, output) == 0 else {
                unlinkat(destinationDirectory, stage.lastPathComponent, 0)
                throw DiskFilesystem.mappedPOSIX("copy catalog template")
            }
            strategy = .sparseCopy
        }
        do {
            guard chmod(stage.path, 0o600) == 0,
                  fstat(descriptor, &after) == 0,
                  before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                  before.st_size == after.st_size,
                  modificationTime(before) == modificationTime(after),
                  try Self.fileDigest(stage) == template.digest else {
                throw StorageError.identityMismatch("catalog template changed")
            }
            _ = try DiskFilesystem.metrics(stage, expectedCapacity: capacity)
            try DiskFilesystem.syncFile(stage)
            return strategy
        } catch {
            try? DiskFilesystem.removeOwnedStagingFile(stage)
            throw error
        }
    }

    private static func fileDigest(_ url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DiskFilesystem.mappedPOSIX("open digest source") }
        defer { close(descriptor) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw DiskFilesystem.mappedPOSIX("read digest source")
            }
            hash.update(data: Data(buffer.prefix(count)))
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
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
