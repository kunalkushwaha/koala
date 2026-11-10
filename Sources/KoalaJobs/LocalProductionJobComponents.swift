import Crypto
import KoalaSystem
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaExecution
import KoalaImage
import KoalaManager
import KoalaResources
import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage

public protocol ProductionJobArtifactResolving: Sendable {
    func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts
}

public protocol ProductionJobImagePulling: Sendable {
    func pullForProductionJob(
        reference: String, operationID: String
    ) async throws -> ResolvedImage
    /// C41 (#424): the image from the cache, or nil when it isn't cached,
    /// its cached content doesn't check out, or it doesn't `fit` (then it is
    /// pulled). C41A: only an image that fits is kept for the operation.
    func cachedForProductionJob(
        reference: String, operationID: String,
        fits: @escaping @Sendable (ResolvedImage) -> Bool
    ) async -> ResolvedImage?
}

extension ProductionJobImagePulling {
    public func cachedForProductionJob(
        reference: String, operationID: String,
        fits: @escaping @Sendable (ResolvedImage) -> Bool
    ) async -> ResolvedImage? { nil }
}

extension ImagePullService: ProductionJobImagePulling {
    public func pullForProductionJob(
        reference: String, operationID: String
    ) async throws -> ResolvedImage {
        try await pull(reference: reference, operationID: operationID)
    }

    public func cachedForProductionJob(
        reference: String, operationID: String,
        fits: @escaping @Sendable (ResolvedImage) -> Bool
    ) async -> ResolvedImage? {
        (try? await resolveCached(reference: reference, operationID: operationID, where: fits)) ?? nil
    }
}

public actor OCIProductionJobArtifactResolver: ProductionJobArtifactResolving {
    private let state: StateStore
    private let images: any ProductionJobImagePulling
    private let bundles: RuntimeBundleStore
    private let defaultRuntimeDigests: [String: String]
    private let expectedFilesystemDevice: UInt64
    /// C41 (#424): where the cause of a failed pull goes (`manager.log`);
    /// the job's error code alone doesn't say it.
    private let report: @Sendable (String) -> Void

    /// Spec modes this resolver serves: jobs, or environment/service VMs
    /// created through `POST /v1/vms` (W07B1).
    private let modes: Set<VMConfigurationMode>

    public init(
        state: StateStore, images: any ProductionJobImagePulling,
        bundles: RuntimeBundleStore,
        defaultRuntimeDigests: [String: String], storageRoot: URL,
        modes: Set<VMConfigurationMode> = [.job],
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        self.modes = modes; self.report = report
        var status = stat()
        guard lstat(storageRoot.standardizedFileURL.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(), !defaultRuntimeDigests.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_CONFIGURATION_INVALID")
        }
        self.state = state; self.images = images; self.bundles = bundles
        self.defaultRuntimeDigests = defaultRuntimeDigests
        self.expectedFilesystemDevice = UInt64(status.st_dev)
    }

    public func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        let accepted = try ConfigurationParser.validateVMSpec(
            Data(intent.canonicalSpecJSON.utf8))
        let spec = accepted.spec
        guard modes.contains(spec.mode) else {
            throw ProductionJobComponentError.identityConflict
        }
        try Self.validateMountSupport(spec)
        let volumes = try await Self.resolveVolumes(
            spec.volumes, state: state, vmID: intent.identity.vmID,
            runID: intent.identity.runID)
        guard spec.image.kind == .oci, spec.profile == .lean,
              let resources = spec.resources else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }
        // C41 (#424): a cached image is used without the registry (the
        // user: as `docker run`; `koala image pull` refreshes a tag). One
        // that doesn't fit the spec is pulled as before; C41A: and isn't
        // kept for the operation.
        let pinned = spec.image.digest
        let fits: @Sendable (ResolvedImage) -> Bool = { image in
            image.platform == HostPlatform.guest && image.prepared != nil
                && (pinned == nil || pinned == image.manifestDigest)
        }
        let image: ResolvedImage
        if let cached = await images.cachedForProductionJob(
            reference: spec.image.reference, operationID: intent.identity.operationID,
            fits: fits), fits(cached) {
            image = cached
        } else {
            do {
                image = try await images.pullForProductionJob(
                    reference: spec.image.reference,
                    operationID: intent.identity.operationID)
            } catch ImageError.unsupportedCapability {
                // L01C5: say what the host lacks (registry access on Linux until
                // L06), not that preparation failed. macOS never throws this.
                throw ProductionJobComponentError.definite("UNSUPPORTED_CAPABILITY")
            } catch {
                // One line: part of an error's text can come from the
                // registry, so control characters are escaped.
                // C41A: Docker Hub answers 401 for an image that doesn't
                // exist, so say that it may not exist.
                let hint = (error as? ImageError) == .unauthorized
                    ? " (the image doesn't exist, or it is private and needs a registry login)" : ""
                let line = "the image \(spec.image.reference) of operation \(intent.identity.operationID) "
                    + "couldn't be pulled or prepared: \(String(reflecting: error))\(hint)"
                report(String(line.unicodeScalars.map {
                    $0.properties.generalCategory == .control
                        ? "\\u{\(String($0.value, radix: 16))}" : String($0)
                }.joined()))
                throw ProductionJobComponentError.definite("IMAGE_PREPARATION_FAILED")
            }
        }
        guard image.platform == HostPlatform.guest,
              spec.image.digest == nil || spec.image.digest == image.manifestDigest,
              let prepared = image.prepared else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }

        let runtimeDigest = spec.runtime?.bundleDigest
            ?? defaultRuntimeDigests[VMConfigurationProfile.lean.rawValue]
        guard let runtimeDigest else {
            throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND")
        }
        do {
            let bundle = try bundles.verify(digest: runtimeDigest)
            guard bundle.manifest.runtimeDigest == runtimeDigest,
                  bundle.manifest.platform == HostPlatform.guest,
                  bundle.manifest.profileFamily == .lean,
                  try await state.artifact(digest: runtimeDigest).kind == "runtime-bundle" else {
                throw ProductionJobComponentError.definite("RUNTIME_INCOMPATIBLE")
            }
        } catch let error as ProductionJobComponentError { throw error }
        // A corrupt or untrusted bundle is reported as such, not as missing (R01B).
        catch let error as RuntimeBundleError { throw ProductionJobComponentError.runtime(error) }
        catch { throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND") }

        let canonical = try Self.resolvedSpec(
            accepted.canonicalData, imageDigest: image.manifestDigest,
            runtimeDigest: runtimeDigest)
        return JobResolvedArtifacts(
            canonicalSpec: canonical, imageDigest: image.manifestDigest,
            preparedImageDigest: prepared.artifactDigest,
            runtimeDigest: runtimeDigest, profileID: "lean",
            vcpus: resources.vcpus, memoryMiB: resources.memoryMiB,
            diskMiB: resources.diskMiB,
            preparedImageBytes: prepared.allocatedBytes,
            expectedFilesystemDevice: expectedFilesystemDevice,
            volumes: volumes)
    }

    /// Shares are authorized with the VM (W05B1). Secrets are resolved by
    /// the lifecycle manager before admission (W06B): a missing grant or
    /// resolver fails the start with `GRANT_REQUIRED`, before any run exists.
    static func validateMountSupport(_ spec: KoalaVMSpec) throws {}

    @_spi(Testing) public static func resolveVolumes(
        _ requested: [VMVolume], state: StateStore, vmID: String,
        runID: String
    ) async throws -> [JobResolvedVolume] {
        guard Set(requested.map(\.name)).count == requested.count else {
            throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
        }
        let disks: [DiskSnapshot]
        do { disks = try await state.disks(includeDeleted: false) }
        catch { throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE") }
        let vmExists: Bool
        do { _ = try await state.vm(id: vmID); vmExists = true }
        catch StateStoreError.notFound { vmExists = false }
        catch { throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE") }
        let candidates: [(disk: DiskSnapshot, attachment: DiskAttachmentSnapshot?)]
        if vmExists {
            candidates = disks.flatMap { disk in
                disk.attachments.filter { $0.vmID == vmID }.map { (disk, $0) }
            }
            guard candidates.count == requested.count else {
                throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
            }
        } else {
            candidates = disks.map { ($0, nil) }
        }
        var resolved: [JobResolvedVolume] = []
        for volume in requested {
            let matches = candidates.filter { candidate in
                candidate.disk.kind == .volume
                    && candidate.disk.name == volume.name
                    && candidate.disk.state != .deleted
                    && (candidate.attachment == nil
                        || (candidate.attachment?.destination == volume.destination
                            && candidate.attachment?.readOnly == volume.readOnly))
            }
            guard matches.count == 1, let disk = matches.first?.disk,
                  disk.state == .ready, let identity = disk.fileIdentity,
                  !identity.isEmpty else {
                throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
            }
            if disk.liveLeaseCount > 0 {
                let owned: Bool
                do {
                    owned = try await state.hasLiveDiskLease(
                        runID: runID, diskID: disk.id)
                } catch {
                    throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
                }
                guard owned else {
                    throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
                }
            }
            resolved.append(JobResolvedVolume(
                diskID: disk.id, name: volume.name,
                destination: volume.destination, readOnly: volume.readOnly,
                capacityBytes: disk.capacityBytes, fileIdentity: identity))
        }
        return resolved
    }

    static func resolvedSpec(
        _ data: Data, imageDigest: String, runtimeDigest: String,
        profile: VMConfigurationProfile? = nil, resources: VMResources? = nil
    ) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var image = root["image"] as? [String: Any] else {
            throw ProductionJobComponentError.identityConflict
        }
        image["digest"] = imageDigest
        root["image"] = image
        root["runtime"] = ["bundleDigest": runtimeDigest]
        if let profile { root["profile"] = profile.rawValue }
        if let resources {
            root["resources"] = [
                "vcpus": resources.vcpus,
                "memoryMiB": resources.memoryMiB,
                "diskMiB": resources.diskMiB,
            ]
        }
        let encoded = try JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        return try ConfigurationParser.validateVMSpec(encoded).canonicalData
    }
}

public actor CatalogProductionJobArtifactResolver: ProductionJobArtifactResolving {
    private let state: StateStore
    private let catalogs: CatalogEntryStore
    private let bundles: RuntimeBundleStore
    private let catalogDigests: [String: String]
    private let runtimeDigestsByFamily: [String: String]
    private let expectedFilesystemDevice: UInt64
    private let modes: Set<VMConfigurationMode>

    public init(
        state: StateStore, catalogs: CatalogEntryStore, bundles: RuntimeBundleStore,
        catalogDigests: [String: String], runtimeDigestsByFamily: [String: String],
        storageRoot: URL, modes: Set<VMConfigurationMode> = [.job]
    ) throws {
        self.modes = modes
        var status = stat()
        guard lstat(storageRoot.standardizedFileURL.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(), !catalogDigests.isEmpty,
              !runtimeDigestsByFamily.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_CONFIGURATION_INVALID")
        }
        self.state = state; self.catalogs = catalogs; self.bundles = bundles
        self.catalogDigests = catalogDigests
        self.runtimeDigestsByFamily = runtimeDigestsByFamily
        self.expectedFilesystemDevice = UInt64(status.st_dev)
    }

    public func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        let accepted = try ConfigurationParser.validateVMSpec(
            Data(intent.canonicalSpecJSON.utf8))
        let spec = accepted.spec
        guard modes.contains(spec.mode) else { throw ProductionJobComponentError.identityConflict }
        try OCIProductionJobArtifactResolver.validateMountSupport(spec)
        let volumes = try await OCIProductionJobArtifactResolver.resolveVolumes(
            spec.volumes, state: state, vmID: intent.identity.vmID,
            runID: intent.identity.runID)
        guard spec.image.kind == .catalog,
              spec.profile == nil || spec.profile == .full,
              let catalogDigest = catalogDigests[spec.image.reference] else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }

        let catalog: VerifiedCatalogEntry
        do { catalog = try catalogs.verify(digest: catalogDigest) }
        catch let error as CatalogEntryError {
            throw ProductionJobComponentError.runtime(error)
        } catch {
            throw ProductionJobComponentError.definite("CATALOG_CORRUPT")
        }
        let manifest = catalog.manifest
        guard manifest.profile == .full, manifest.platform == HostPlatform.guest,
              spec.image.digest == nil || spec.image.digest == manifest.imageDigest else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }
        let defaults = VMResources(
            vcpus: Int(manifest.resources.vcpus),
            memoryMiB: Int(manifest.resources.memoryMiB),
            diskMiB: Int(manifest.resources.diskMiB))
        let resources = spec.resources ?? defaults
        guard resources.diskMiB == defaults.diskMiB else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }

        let runtimeDigest = spec.runtime?.bundleDigest
            ?? runtimeDigestsByFamily[manifest.runtimeFamily]
        guard let runtimeDigest else {
            throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND")
        }
        let bundle: VerifiedRuntimeBundle
        do { bundle = try bundles.verify(digest: runtimeDigest) }
        catch let error as RuntimeBundleError {
            throw ProductionJobComponentError.runtime(error)
        } catch {
            throw ProductionJobComponentError.runtime(RuntimeBundleError.corrupt)
        }
        guard bundle.manifest.runtimeDigest == runtimeDigest,
              bundle.manifest.platform == HostPlatform.guest,
              bundle.manifest.profileFamily == .full,
              bundle.manifest.filesystemBuilder == manifest.runtimeFamily else {
            throw ProductionJobComponentError.definite("RUNTIME_INCOMPATIBLE")
        }
        let roles = Dictionary(uniqueKeysWithValues: bundle.artifacts.map {
            ($0.descriptor.role, $0)
        })
        let required = [
            "kernel", "root-filesystem", "package-lock",
            "control-base-filesystem", "control-writable-template",
        ]
        let (requestedDiskBytes, diskOverflow) = Int64(resources.diskMiB)
            .multipliedReportingOverflow(by: 1_048_576)
        let (maximumBackingBytes, backingOverflow) = requestedDiskBytes
            .addingReportingOverflow(1_073_741_824)
        guard !diskOverflow, !backingOverflow,
              required.allSatisfy({ roles[$0] != nil }),
              let root = roles["root-filesystem"],
              let packageLock = roles["package-lock"],
              packageLock.descriptor.sha256 == manifest.provenance.packageLockSHA256,
              root.descriptor.sizeBytes >= requestedDiskBytes,
              root.descriptor.sizeBytes <= maximumBackingBytes,
              root.descriptor.sizeBytes % 4096 == 0 else {
            throw ProductionJobComponentError.definite("RUNTIME_INCOMPATIBLE")
        }
        let rootDigest = "sha256:" + root.descriptor.sha256
        let expectedRelativePath = "bundles/sha256/\(runtimeDigest.dropFirst(7))/blobs/sha256/\(root.descriptor.sha256)"
        do {
            let runtimeRecord = try await state.artifact(digest: runtimeDigest)
            let rootRecord = try await state.artifact(digest: rootDigest)
            guard runtimeRecord.kind == "runtime-bundle",
                  rootRecord.kind == "catalog-root-ext4",
                  rootRecord.relativePath == expectedRelativePath,
                  rootRecord.logicalBytes == root.descriptor.sizeBytes else {
                throw ProductionJobComponentError.definite("RUNTIME_INCOMPATIBLE")
            }
        } catch let error as ProductionJobComponentError { throw error }
        catch { throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND") }
        do {
            try bundles.revalidate(artifact: root, in: bundle)
            try bundles.revalidate(artifact: packageLock, in: bundle)
        } catch let error as RuntimeBundleError {
            throw ProductionJobComponentError.runtime(error)
        } catch {
            throw ProductionJobComponentError.runtime(RuntimeBundleError.corrupt)
        }

        var observed = stat()
        guard lstat(root.url.path, &observed) == 0,
              (observed.st_mode & S_IFMT) == S_IFREG,
              UInt64(observed.st_dev) == root.identity.device,
              UInt64(observed.st_ino) == root.identity.inode,
              Int64(observed.st_size) == root.identity.sizeBytes else {
            throw ProductionJobComponentError.runtime(RuntimeBundleError.corrupt)
        }
        let canonical = try OCIProductionJobArtifactResolver.resolvedSpec(
            accepted.canonicalData, imageDigest: manifest.imageDigest,
            runtimeDigest: runtimeDigest, profile: .full, resources: resources)
        do {
            try await state.addArtifactReference(
                digest: rootDigest, ownerKind: .operation,
                ownerID: intent.identity.operationID)
        } catch {
            throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND")
        }
        return JobResolvedArtifacts(
            canonicalSpec: canonical, imageDigest: manifest.imageDigest,
            preparedImageDigest: rootDigest, runtimeDigest: runtimeDigest,
            profileID: VMConfigurationProfile.full.rawValue,
            vcpus: resources.vcpus, memoryMiB: resources.memoryMiB,
            diskMiB: resources.diskMiB,
            preparedImageBytes: Int64(observed.st_blocks) * 512,
            expectedFilesystemDevice: expectedFilesystemDevice,
            writableDiskBytes: root.descriptor.sizeBytes,
            writableTemplate: WritableDiskTemplateBinding(
                digest: rootDigest, url: root.url,
                identity: DiskDescriptorIdentity(
                    device: root.identity.device, inode: root.identity.inode,
                    sizeBytes: root.identity.sizeBytes, changeNanoseconds: root.identity.changeNanoseconds)),
            volumes: volumes)
    }
}

public actor LocalProductionJobComponents: ProductionJobComponents {
    private let state: StateStore
    private let artifacts: any ProductionJobArtifactResolving
    private let admission: ResourceAdmissionController
    private let storage: DiskStorageService
    private let lifecycle: LifecycleManager
    private let executionEnforcer: ExecutionEnforcer
    private let cleanup: JobCleanupCoordinator
    private let budget: ResourceBudget
    private let koalaRoots: [URL]

    /// `koalaRoots` lists every Koala-owned root (state, storage, runtime,
    /// artifacts, scratch); a host share may not equal, contain or lie inside
    /// any of them. A job with shares is refused when none are configured.
    public init(
        state: StateStore, artifacts: any ProductionJobArtifactResolving,
        admission: ResourceAdmissionController, storage: DiskStorageService,
        lifecycle: LifecycleManager, executionEnforcer: ExecutionEnforcer,
        cleanup: JobCleanupCoordinator,
        budget: ResourceBudget = .production, koalaRoots: [URL] = []
    ) {
        self.state = state; self.artifacts = artifacts
        self.admission = admission; self.storage = storage
        self.lifecycle = lifecycle; self.executionEnforcer = executionEnforcer
        self.cleanup = cleanup; self.budget = budget; self.koalaRoots = koalaRoots
    }

    public func resolveArtifacts(
        _ intent: JobIntentSnapshot
    ) async throws -> JobResolvedArtifacts {
        try await artifacts.resolve(intent)
    }

    public func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws {
        do {
            _ = try await admission.reservePreparation(
                id: "job-preparation-\(intent.identity.operationID)",
                vmID: nil,
                operationID: intent.identity.operationID,
                bytes: artifacts.preparedImageBytes,
                expectedFilesystemDevice: artifacts.expectedFilesystemDevice)
        } catch let error as ResourceAdmissionError {
            switch error {
            case .cancelled:
                throw CancellationError()
            default:
                throw ProductionJobComponentError.definite("RESOURCE_ADMISSION_FAILED")
            }
        }
    }

    public func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot {
        let vm: VMSnapshot
        if let existing = try await existingVM(id: intent.identity.vmID) {
            let spec = try await state.currentSpec(vmID: existing.id)
            guard spec.generation == 1,
                  spec.normalizedJSON == String(decoding: artifacts.canonicalSpec, as: UTF8.self),
                  spec.imageDigest == artifacts.imageDigest,
                  spec.runtimeDigest == artifacts.runtimeDigest,
                  spec.profileID == artifacts.profileID else {
                throw ProductionJobComponentError.identityConflict
            }
            vm = existing
        } else {
            let parsed = try ConfigurationParser.validateVMSpec(
                artifacts.canonicalSpec).spec
            let grants = try authorizeShares(parsed.shares)
            // Jobs are removed after termination; environment and service
            // VMs (POST /v1/vms) are retained until explicitly removed.
            let mode = VMMode(rawValue: parsed.mode.rawValue) ?? .job
            vm = try await state.createVM(VMCreation(
                id: intent.identity.vmID, name: parsed.name, mode: mode,
                cleanupPolicy: mode == .job ? .remove : .retain,
                normalizedSpec: artifacts.canonicalSpec,
                imageDigest: artifacts.imageDigest,
                runtimeDigest: artifacts.runtimeDigest,
                profileID: artifacts.profileID,
                operationID: intent.identity.createOperationID,
                createdAt: timestamp(), shareGrants: grants))
        }
        try await Self.transferPreparedImageOwnership(
            state: state, intent: intent, artifacts: artifacts)
        return vm
    }

    /// Authorizes host shares once, when the VM is created or its spec is
    /// replaced; start revalidates.
    func authorizeShares(_ shares: [VMShare]) throws -> [ShareGrantRecord] {
        guard !shares.isEmpty else { return [] }
        guard !koalaRoots.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_CONFIGURATION_INVALID")
        }
        do {
            return try ShareGrantAuthorizer.authorize(
                shares.map {
                    ShareGrantRequest(
                        source: $0.source, destination: $0.destination, readOnly: $0.readOnly)
                },
                koalaRoots: koalaRoots, at: timestamp())
        } catch let error as ShareGrantError {
            throw ProductionJobComponentError.refused(code: error.code, reason: error.reason)
        }
    }

    public func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        let bytes = artifacts.writableDiskBytes
        do {
            let result: ManagedDiskResult
            if let template = artifacts.writableTemplate {
                result = try await storage.createWritableDisk(
                    id: intent.identity.writableDiskID, vmID: intent.identity.vmID,
                    capacityBytes: bytes,
                    operationID: intent.identity.createOperationID,
                    template: template)
            } else {
                result = try await storage.createWritableDisk(
                    id: intent.identity.writableDiskID, vmID: intent.identity.vmID,
                    capacityBytes: bytes,
                    operationID: intent.identity.createOperationID)
            }
            let disk = result.disk
            try await Self.ensureVolumeAttachments(
                state: state, storage: storage, vmID: vm.id,
                volumes: artifacts.volumes)
            let current = try await state.vm(id: vm.id)
            if current.observedState == .creating {
                _ = try await state.completeCreation(
                    vmID: current.id,
                    operationID: intent.identity.createOperationID,
                    completedAt: timestamp())
            }
            _ = try await state.releaseOperationReservations(
                operationID: intent.identity.operationID,
                releasedAt: timestamp())
            return disk
        } catch StorageError.identityMismatch, StorageError.unsafePath {
            throw ProductionJobComponentError.identityConflict
        } catch StorageError.hostSpaceExhausted {
            throw ProductionJobComponentError.definite("STORAGE_SPACE_EXHAUSTED")
        } catch let error as ProductionJobComponentError {
            throw error
        } catch {
            throw ProductionJobComponentError.definite("STORAGE_PREPARATION_FAILED")
        }
    }

    @_spi(Testing) public static func ensureVolumeAttachments(
        state: StateStore, storage: DiskStorageService, vmID: String,
        volumes: [JobResolvedVolume]
    ) async throws {
        for volume in volumes {
            let disk: DiskSnapshot
            do { disk = try await state.disk(id: volume.diskID) }
            catch {
                throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
            }
            guard disk.kind == .volume, disk.name == volume.name,
                  disk.state == .ready, disk.capacityBytes == volume.capacityBytes,
                  disk.fileIdentity == volume.fileIdentity else {
                throw ProductionJobComponentError.identityConflict
            }
            let existing = disk.attachments.filter { $0.vmID == vmID }
            guard existing.count <= 1 else {
                throw ProductionJobComponentError.identityConflict
            }
            if let attachment = existing.first {
                guard attachment.destination == volume.destination,
                      attachment.readOnly == volume.readOnly else {
                    throw ProductionJobComponentError.identityConflict
                }
            } else {
                do {
                    try await storage.attachVolume(
                        id: disk.id, vmID: vmID,
                        destination: volume.destination, readOnly: volume.readOnly)
                } catch {
                    throw ProductionJobComponentError.definite(
                        "JOB_VOLUMES_UNAVAILABLE")
                }
            }
        }
    }

    public func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        if try await existingRun(id: intent.identity.runID) == nil {
            // Deadlines that expired while the host slept are durably accepted
            // before this job admits new guest work.
            try await executionEnforcer.rescan()
            let profile: ResourceProfile = artifacts.profileID == "full" ? .full : .lean
            let leases = Self.runLeases(
                runID: intent.identity.runID, writableDiskID: writableDisk.id,
                volumes: artifacts.volumes)
            let request = RunCreation(
                id: intent.identity.runID, vmID: intent.identity.vmID,
                operationID: intent.identity.startOperationID,
                ownerInstanceID: Self.stableUUID("worker:\(intent.identity.runID)"),
                createdAt: timestamp(), leases: leases, reservations: [
                    RunReservation(
                        id: "run-memory-\(intent.identity.runID)",
                        kind: .guestMemory,
                        bytes: try Self.bytes(mib: artifacts.memoryMiB)),
                    RunReservation(
                        id: "run-overhead-\(intent.identity.runID)",
                        kind: .hostOverhead, bytes: budget.overhead(for: profile)),
                    RunReservation(
                        id: "run-growth-\(intent.identity.runID)",
                        kind: .diskGrowth, bytes: budget.growth(for: .job)),
                ])
            do {
                _ = try await lifecycle.start(ManagerStartRequest(
                    run: request,
                    expectedFilesystemDevice: artifacts.expectedFilesystemDevice))
            } catch let error as ResourceAdmissionError {
                switch error {
                case .cancelled: throw CancellationError()
                default:
                    throw ProductionJobComponentError.definite("RESOURCE_ADMISSION_FAILED")
                }
            } catch ManagerError.grantRequired(let detail) {
                // A share changed after authorization; nothing started, and
                // the job fails rather than silently re-authorizing.
                throw ProductionJobComponentError.refused(
                    code: "GRANT_REQUIRED", reason: ShareGrantError.reason(of: detail))
            }
        }
        let observation = try await executionObservation(intent)
        if observation.phase == .active {
            // Arms the primary's persisted deadline; rescan never duplicates a
            // timer, and a failed attempt is retried by the next observation.
            try? await executionEnforcer.rescan()
        }
        return observation
    }

    @_spi(Testing) public static func runLeases(
        runID: String, writableDiskID: String,
        volumes: [JobResolvedVolume]
    ) -> [RunLease] {
        [RunLease(
            id: "run-disk-\(runID)", diskID: writableDiskID,
        )] + volumes.map {
            RunLease(
                id: "run-volume-\(runID)-\($0.diskID)", diskID: $0.diskID)
        }
    }

    public func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        guard let run = try await existingRun(id: intent.identity.runID) else { return }
        if let execution = try await existingExecution(
            id: intent.identity.executionID),
           [.pending, .running].contains(execution.state) {
            _ = try await executionEnforcer.cancel(
                executionID: execution.id, idempotencyKey: nil,
                operationID: Self.stableUUID(
                    "job-execution-cancel:\(intent.identity.operationID)"))
            throw ProductionJobComponentError.uncertain("CANCEL_IN_PROGRESS")
        }
        guard run.terminationConfirmedAt == nil else { return }
        _ = try await lifecycle.stop(ManagerStopRequest(
            vmID: intent.identity.vmID, runID: run.id,
            operationID: Self.stableUUID("job-cancel:\(intent.identity.operationID)"),
            kind: "stop"))
    }

    public func resumePendingEnforcement(_ intent: JobIntentSnapshot) async throws -> Bool {
        guard let enforcement = try await state.executionEnforcement(
            executionID: intent.identity.executionID),
              enforcement.checkpoint != .completed else { return false }
        // The enforcer's own stop could not confirm termination; stop the VM
        // under the job's identity, then let the enforcer observe the
        // confirmed termination and record its decided reason.
        let termination = try await ensureTermination(intent, cause: .workload)
        if termination.confirmed { try await executionEnforcer.rescan() }
        return true
    }

    public func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        guard let vm = try await existingVM(id: intent.identity.vmID) else {
            return JobTerminationObservation(
                identity: intent.identity, confirmed: true, vmState: nil,
                executionState: nil, executionReason: nil)
        }
        if let run = try await existingRun(id: intent.identity.runID) {
            if run.terminationConfirmedAt == nil {
                let stopped = try await lifecycle.stop(ManagerStopRequest(
                    vmID: vm.id, runID: run.id,
                    operationID: Self.stableUUID(
                        "job-termination:\(intent.identity.operationID)"),
                    kind: "stop"))
                if stopped.observedState == .terminationUnknown {
                    return JobTerminationObservation(
                        identity: intent.identity, confirmed: false,
                        vmState: stopped.observedState, executionState: nil,
                        executionReason: nil)
                }
            }
            let current = try await state.run(id: run.id)
            let execution = try await existingExecution(
                id: intent.identity.executionID)
            return JobTerminationObservation(
                identity: intent.identity,
                confirmed: current.terminationConfirmedAt != nil,
                vmState: try await state.vm(id: vm.id).observedState,
                executionState: execution?.state,
                executionReason: cause == .cancellation ? .cancelled : execution?.reason)
        }
        switch vm.observedState {
        case .creating:
            switch cause {
            case .cancellation:
                _ = try await state.cancelCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    completedAt: timestamp())
            case .infrastructureFailure(let code):
                _ = try await state.failCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    errorCode: code, completedAt: timestamp())
            case .workload:
                throw ProductionJobComponentError.identityConflict
            }
        case .stopped:
            _ = try await state.beginVMDeletion(LifecycleOperationRequest(
                id: Self.stableUUID("job-remove:\(intent.identity.operationID)"),
                vmID: vm.id, kind: "remove", createdAt: timestamp()))
        case .deleting, .deleted: break
        case .starting, .running, .degraded, .stopping, .terminationUnknown, .failed:
            throw ProductionJobComponentError.uncertain("TERMINATION_UNCERTAIN")
        }
        return JobTerminationObservation(
            identity: intent.identity, confirmed: true,
            vmState: try await state.vm(id: vm.id).observedState,
            executionState: nil,
            executionReason: cause == .cancellation ? .cancelled : nil)
    }

    public func ensureCleanup(
        _ intent: JobIntentSnapshot,
        termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        guard let vm = try await existingVM(id: intent.identity.vmID) else {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
            return JobCleanupObservation(
                vmID: intent.identity.vmID, done: true,
                vmState: nil, cleanupState: "done")
        }
        if vm.observedState == .deleted, vm.cleanupState == "done" {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
            return JobCleanupObservation(
                vmID: vm.id, done: true, vmState: .deleted,
                cleanupState: "done")
        }
        await cleanup.notifyCleanup(vmID: vm.id)
        let current = try await state.vm(id: vm.id)
        if current.observedState == .deleted, current.cleanupState == "done" {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
        }
        return JobCleanupObservation(
            vmID: current.id,
            done: current.observedState == .deleted && current.cleanupState == "done",
            vmState: current.observedState,
            cleanupState: current.cleanupState,
            errorCode: current.cleanupState == "done" ? nil : "CLEANUP_RETRYING")
    }

    static func transferPreparedImageOwnership(
        state: StateStore, intent: JobIntentSnapshot,
        artifacts: JobResolvedArtifacts
    ) async throws {
        try await state.addArtifactReference(
            digest: artifacts.preparedImageDigest, ownerKind: .vmSpec,
            ownerID: "\(intent.identity.vmID):1")
        _ = try await state.removeArtifactReference(
            digest: artifacts.preparedImageDigest, ownerKind: .operation,
            ownerID: intent.identity.operationID)
    }

    static func releaseOuterOwnership(
        state: StateStore, intent: JobIntentSnapshot, releasedAt: String
    ) async throws {
        _ = try await state.releaseOperationReservations(
            operationID: intent.identity.operationID, releasedAt: releasedAt)
        _ = try await state.removeArtifactReferences(
            ownerKind: .operation, ownerID: intent.identity.operationID)
    }

    private func existingVM(id: String) async throws -> VMSnapshot? {
        do { return try await state.vm(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func existingRun(id: String) async throws -> RunSnapshot? {
        do { return try await state.run(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func existingExecution(id: String) async throws -> ExecutionSnapshot? {
        do { return try await state.execution(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func executionObservation(
        _ intent: JobIntentSnapshot
    ) async throws -> JobExecutionObservation {
        let vm = try await state.vm(id: intent.identity.vmID)
        let run = try await state.run(id: intent.identity.runID)
        let execution = try await existingExecution(id: intent.identity.executionID)
        let startOperation: OperationSnapshot?
        do {
            startOperation = try await state.operation(
                id: intent.identity.startOperationID)
        } catch StateStoreError.notFound {
            startOperation = nil
        }
        let phase: JobExecutionPhase
        if vm.observedState == .terminationUnknown {
            phase = .terminationUncertain
        } else if execution?.reason == .startFailed
                    || (execution == nil && (vm.observedState == .failed
                        || startOperation?.state == .failed)) {
            phase = .startFailed
        } else if let execution,
                  [.completed, .failed].contains(execution.state) {
            phase = .terminal
        } else if run.terminationConfirmedAt != nil {
            phase = .terminationUncertain
        } else {
            phase = .active
        }
        return JobExecutionObservation(
            identity: intent.identity, vmState: vm.observedState,
            executionState: execution?.state,
            executionReason: execution?.reason, phase: phase)
    }

    private static func bytes(mib: Int) throws -> Int64 {
        let (value, overflow) = Int64(mib).multipliedReportingOverflow(by: 1_048_576)
        guard !overflow else { throw ProductionJobComponentError.identityConflict }
        return value
    }

    private static func stableUUID(_ input: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }

    private func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
