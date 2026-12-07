import Crypto
import KoalaSystem
import Foundation
import KoalaCore
import KoalaManager
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker

public struct RuntimeResolverProfilePolicy: Sendable {
    public let profile: WorkerProfile
    public let capabilities: RuntimeHostCapabilities
    public let bootTimeoutSeconds: Int

    public init(
        profile: WorkerProfile, capabilities: RuntimeHostCapabilities,
        bootTimeoutSeconds: Int
    ) {
        self.profile = profile
        self.capabilities = capabilities
        self.bootTimeoutSeconds = bootTimeoutSeconds
    }
}

public struct RuntimeBundleLaunchPlanResolver: WorkerLaunchPlanResolving {
    private let state: StateStore
    private let bundles: RuntimeBundleStore
    private let storage: DiskStorageService
    private let policies: [String: RuntimeResolverProfilePolicy]
    private let scratchRoot: URL
    private let preparedImageRoot: URL?
    private let preparedImageDevice: UInt64?

    public init(
        state: StateStore, bundles: RuntimeBundleStore,
        storage: DiskStorageService,
        policies: [String: RuntimeResolverProfilePolicy], scratchRoot: URL,
        preparedImageRoot: URL? = nil
    ) throws {
        guard !policies.isEmpty else {
            throw RuntimeProcessError.invalidConfiguration("runtime profile catalog")
        }
        let root = scratchRoot.standardizedFileURL
        guard root.path.hasPrefix("/") else {
            throw RuntimeProcessError.invalidConfiguration("runtime scratch root")
        }
        try Self.prepareDirectory(root)
        let prepared: (URL, UInt64)?
        if let preparedImageRoot {
            let value = preparedImageRoot.standardizedFileURL
            var status = stat()
            guard value.path.hasPrefix("/"), lstat(value.path, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFDIR,
                  status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
                throw RuntimeProcessError.unsafeRuntimePath("prepared image root")
            }
            prepared = (value, UInt64(status.st_dev))
        } else { prepared = nil }
        self.state = state; self.bundles = bundles
        self.storage = storage
        self.policies = policies
        self.scratchRoot = root
        self.preparedImageRoot = prepared?.0
        self.preparedImageDevice = prepared?.1
    }

    public func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        let scratchLayout = try RuntimeLayout(root: scratchRoot, runID: request.run.id)
        guard request.vm.id == request.run.vmID,
              request.vm.id == request.spec.vmID,
              request.vm.observedState == .starting,
              request.vm.currentSpecGeneration == request.spec.generation,
              request.run.bootSpecGeneration == request.spec.generation,
              request.spec.generation > 0,
              request.run.terminationConfirmedAt == nil,
              request.run.liveLeaseCount > 0 else {
            throw RuntimeProcessError.invalidConfiguration("launch generation binding")
        }
        guard let policy = policies[request.spec.profileID],
              (1...300).contains(policy.bootTimeoutSeconds) else {
            throw RuntimeProcessError.invalidConfiguration("runtime profile identity")
        }
        let resources = try Self.resources(
            normalizedJSON: request.spec.normalizedJSON, profile: policy.profile,
            runtimeDigest: request.spec.runtimeDigest)
        let bundle = try bundles.verify(digest: request.spec.runtimeDigest)
        guard bundle.manifest.runtimeDigest == request.spec.runtimeDigest,
              bundle.manifest.profileFamily == policy.capabilities.profileFamily,
              bundle.manifest.upstreamAdapter.commit
                == GuestAdapter.commit else {
            throw RuntimeProcessError.invalidConfiguration("runtime selection identity")
        }
        try RuntimeCompatibilityPolicy.validate(
            current: bundle, candidate: bundle, capabilities: policy.capabilities)
        guard let deviceMajor = Int(exactly: bundle.manifest.deviceProfileMajor),
              let protocolMinimumMajor = Int(exactly:
                bundle.manifest.koalaGuestProtocol.minimum.major),
              let protocolMinimumMinor = Int(exactly:
                bundle.manifest.koalaGuestProtocol.minimum.minor),
              let protocolMaximumMajor = Int(exactly:
                bundle.manifest.koalaGuestProtocol.maximum.major),
              let protocolMaximumMinor = Int(exactly:
                bundle.manifest.koalaGuestProtocol.maximum.minor) else {
            throw RuntimeProcessError.invalidConfiguration("runtime numeric identity")
        }
        let roles = Dictionary(uniqueKeysWithValues: bundle.artifacts.map {
            ($0.descriptor.role, $0)
        })
        guard let kernel = roles["kernel"] else {
            throw RuntimeProcessError.invalidConfiguration("runtime kernel role")
        }
        let disk: WritableDiskLaunchBinding
        let volumeBindings: [VolumeDiskLaunchBinding]
        do {
            disk = try await storage.acquireWritableLaunchBinding(
                vmID: request.vm.id, runID: request.run.id)
            volumeBindings = try await storage.acquireVolumeLaunchBindings(
                vmID: request.vm.id, runID: request.run.id)
        } catch {
            // C64 (#521): say which disk and why, not only where.
            throw RuntimeProcessError.invalidConfiguration("storage launch binding: \(error)")
        }
        let requestedVolumes = try Self.volumes(
            normalizedJSON: request.spec.normalizedJSON)
        guard requestedVolumes.count == volumeBindings.count,
              zip(requestedVolumes, volumeBindings).allSatisfy({ requested, binding in
                  binding.disk.name == requested.name
                      && binding.destination == requested.destination
                      && binding.readOnly == requested.readOnly
              }) else {
            throw RuntimeProcessError.invalidConfiguration("volume attachment identity")
        }
        let volumeFilesystems = volumeBindings.map {
            WorkerVolumeFilesystem(
                path: $0.url.path, identity: Self.identity($0.identity),
                destination: $0.destination, readOnly: $0.readOnly)
        }
        let initialPath: String
        let initialIdentity: WorkerFileIdentity
        let rootPath: String
        let rootIdentity: WorkerFileIdentity
        let controlPath: String?
        let controlIdentity: WorkerFileIdentity?
        let writablePath: String
        let writableIdentity: WorkerFileIdentity
        switch policy.profile {
        case .lean:
            guard let initial = roles["init-filesystem"],
                  let runtimeRoot = roles["base-filesystem"] else {
                throw RuntimeProcessError.invalidConfiguration("lean runtime roles")
            }
            try bundles.revalidate(artifact: initial, in: bundle)
            try bundles.revalidate(artifact: runtimeRoot, in: bundle)
            initialPath = initial.url.standardizedFileURL.path
            initialIdentity = Self.identity(initial)
            writablePath = disk.url.path
            writableIdentity = Self.identity(disk.identity)
            // Every lean VM boots its image (W01F): a per-run clone of the
            // pinned prepared image is the root, and the runtime's base
            // filesystem is Koala's read-only control root. The writable
            // layer is the VM's disk, so environment and service changes
            // persist and a job's are discarded with it.
            let workload = try await preparedImage(request)
            let staged = try Self.clonePreparedWorkload(
                source: workload.path, digest: workload.digest,
                size: workload.identity.sizeBytes,
                directory: scratchLayout.directory)
            rootPath = staged.path
            rootIdentity = staged.identity
            controlPath = runtimeRoot.url.standardizedFileURL.path
            controlIdentity = Self.identity(runtimeRoot)
        case .full:
            guard roles["root-filesystem"] != nil,
                  roles["package-lock"] != nil,
                  let root = roles["control-base-filesystem"],
                  let writable = roles["control-writable-template"] else {
                throw RuntimeProcessError.invalidConfiguration("full runtime roles")
            }
            try bundles.revalidate(artifact: root, in: bundle)
            try bundles.revalidate(artifact: writable, in: bundle)
            initialPath = disk.url.path
            initialIdentity = Self.identity(disk.identity)
            let clone = try Self.cloneRuntimeRoot(root, directory: scratchLayout.directory)
            rootPath = clone.path; rootIdentity = clone.identity
            controlPath = nil; controlIdentity = nil
            let scratch = try Self.cloneControlWritable(
                writable, directory: scratchLayout.directory)
            writablePath = scratch.path
            writableIdentity = try WorkerFileIdentity.capture(path: scratch.path)
        }

        try bundles.revalidate(artifact: kernel, in: bundle)
        return WorkerLaunchPlan(
            profile: policy.profile, runtimeDigest: bundle.manifest.runtimeDigest,
            kernelPath: kernel.url.standardizedFileURL.path,
            kernelIdentity: Self.identity(kernel),
            initialFilesystemPath: initialPath,
            initialFilesystemIdentity: initialIdentity,
            rootFilesystemPath: rootPath,
            rootFilesystemIdentity: rootIdentity,
            controlFilesystemPath: controlPath,
            controlFilesystemIdentity: controlIdentity,
            writableFilesystemPath: writablePath,
            writableFilesystemIdentity: writableIdentity,
            volumeFilesystems: volumeFilesystems,
            // Only the grants the manager revalidated for this launch.
            shareDirectories: request.shareGrants
                .sorted { $0.destination < $1.destination }
                .map {
                    WorkerShareDirectory(
                        path: $0.sourcePath, device: $0.device, inode: $0.inode,
                        destination: $0.destination, readOnly: $0.readOnly)
                },
            cpuCount: resources.cpuCount, memoryMiB: resources.memoryMiB,
            bootTimeoutSeconds: policy.bootTimeoutSeconds,
            guestProtocolMinimum: WorkerProtocolVersion(
                major: protocolMinimumMajor, minor: protocolMinimumMinor),
            guestProtocolMaximum: WorkerProtocolVersion(
                major: protocolMaximumMajor, minor: protocolMaximumMinor),
            deviceProfileMajor: deviceMajor,
            adapterCommit: bundle.manifest.upstreamAdapter.commit,
            runtimeProfile: policy.profile,
            platform: bundle.manifest.platform)
    }

    private static func volumes(
        normalizedJSON: String
    ) throws -> [(name: String, destination: String, readOnly: Bool)] {
        guard let root = try JSONSerialization.jsonObject(
            with: Data(normalizedJSON.utf8)) as? [String: Any] else {
            throw RuntimeProcessError.invalidConfiguration("normalized volume spec")
        }
        guard let rawValues = root["volumes"] else { return [] }
        guard let values = rawValues as? [[String: Any]], values.count <= 32 else {
            throw RuntimeProcessError.invalidConfiguration("normalized volume spec")
        }
        let result = try values.map { value -> (
            name: String, destination: String, readOnly: Bool
        ) in
            guard value.count == 3, let name = value["name"] as? String,
                  let destination = value["destination"] as? String,
                  let readOnly = value["readOnly"] as? Bool else {
                throw RuntimeProcessError.invalidConfiguration("normalized volume fields")
            }
            return (name, destination, readOnly)
        }
        return result.sorted { $0.destination < $1.destination }
    }

    private func preparedImage(
        _ request: WorkerLaunchRequest
    ) async throws -> (path: String, identity: WorkerFileIdentity, digest: String) {
        guard let preparedImageRoot, let preparedImageDevice else {
            throw RuntimeProcessError.invalidConfiguration("prepared image root unavailable")
        }
        let owner = "\(request.vm.id):\(request.spec.generation)"
        let matches = try await state.artifactReferences(
            ownerKind: .vmSpec, ownerID: owner).filter { $0.kind == "prepared-ext4" }
        guard matches.count == 1, let artifact = matches.first,
              artifact.digest.hasPrefix("sha256:"), artifact.digest.count == 71 else {
            throw RuntimeProcessError.invalidConfiguration("prepared image reference")
        }
        let hex = String(artifact.digest.dropFirst(7))
        guard hex.count == 64,
              hex.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              artifact.relativePath == "prepared/blobs/sha256/\(hex)" else {
            throw RuntimeProcessError.invalidConfiguration("prepared image record")
        }
        let url = preparedImageRoot.appendingPathComponent(artifact.relativePath)
            .standardizedFileURL
        guard url.path.hasPrefix(preparedImageRoot.path + "/") else {
            throw RuntimeProcessError.unsafeRuntimePath("prepared image path")
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.invalidConfiguration("prepared image unavailable")
        }
        defer { close(descriptor) }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == geteuid(), before.st_mode & 0o222 == 0,
              UInt64(before.st_dev) == preparedImageDevice,
              Int64(before.st_size) == artifact.logicalBytes else {
            throw RuntimeProcessError.unsafeRuntimePath("prepared image identity")
        }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            guard count >= 0 else {
                throw RuntimeProcessError.invalidConfiguration("prepared image read")
            }
            if count == 0 { break }
            hash.update(data: Data(buffer[0..<count]))
        }
        guard fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              modificationTime(before) == modificationTime(after),
              "sha256:" + hash.finalize().map({ String(format: "%02x", $0) }).joined()
                == artifact.digest else {
            throw RuntimeProcessError.invalidConfiguration("prepared image changed")
        }
        return (url.path, WorkerFileIdentity(
            device: UInt64(before.st_dev), inode: UInt64(before.st_ino),
            sizeBytes: Int64(before.st_size), changeNanoseconds: replacementStamp(before)), artifact.digest)
    }

    private static func resources(
        normalizedJSON: String, profile: WorkerProfile, runtimeDigest: String
    ) throws -> (cpuCount: Int, memoryMiB: Int) {
        let document: StrictJSONDocument
        do { document = try StrictJSONDocument.parse(Data(normalizedJSON.utf8)) }
        catch {
            throw RuntimeProcessError.invalidConfiguration("normalized launch spec")
        }
        guard case .object(let spec) = document.root,
              case .string(let profileValue)? = spec["profile"],
              profileValue == profile.rawValue,
              case .object(let runtime)? = spec["runtime"],
              case .string(let selectedDigest)? = runtime["bundleDigest"],
              selectedDigest == runtimeDigest,
              case .object(let resources)? = spec["resources"],
              case .integer(let cpu)? = resources["vcpus"],
              case .integer(let memory)? = resources["memoryMiB"],
              let cpuCount = Int(exactly: cpu),
              let memoryMiB = Int(exactly: memory),
              (1...32).contains(cpuCount),
              (256...262_144).contains(memoryMiB) else {
            throw RuntimeProcessError.invalidConfiguration("normalized launch resources")
        }
        return (cpuCount, memoryMiB)
    }

    private static func identity(_ artifact: VerifiedRuntimeArtifact) -> WorkerFileIdentity {
        WorkerFileIdentity(
            device: artifact.identity.device, inode: artifact.identity.inode,
            sizeBytes: artifact.identity.sizeBytes, changeNanoseconds: artifact.identity.changeNanoseconds)
    }

    private static func identity(_ value: DiskDescriptorIdentity) -> WorkerFileIdentity {
        WorkerFileIdentity(
            device: value.device, inode: value.inode, sizeBytes: value.sizeBytes,
            changeNanoseconds: value.changeNanoseconds)
    }

    /// Containerization attaches the container rootfs to VZ writable and
    /// remounts it read-only in the guest, so a shared, content-addressed
    /// runtime image is never attached directly: each run gets its own clone.
    public func removeScratch(runID: String) async {
        RunScratchRemover.remove(root: scratchRoot, runID: runID)
    }

    public func reconcileScratch(keeping runIDs: Set<String>) async {
        for runID in RunScratchRemover.runIDs(root: scratchRoot) where !runIDs.contains(runID) {
            RunScratchRemover.remove(root: scratchRoot, runID: runID)
        }
    }

    private static func cloneRuntimeRoot(
        _ artifact: VerifiedRuntimeArtifact, directory: URL
    ) throws -> (path: String, identity: WorkerFileIdentity) {
        try ensureScratchDirectory(directory)
        let destination = directory.appendingPathComponent("runtime-root.ext4")
        guard cloneOrSparseCopy(artifact.url.path, destination.path).result == 0,  // L06A
              chmod(destination.path, 0o600) == 0 else {
            let saved = errno
            _ = unlink(destination.path)
            throw RuntimeProcessError.process("runtime root clone errno \(saved)")
        }
        var value = stat()
        guard lstat(destination.path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_uid == geteuid(), Int64(value.st_size) == artifact.identity.sizeBytes else {
            _ = unlink(destination.path)
            throw RuntimeProcessError.unsafeRuntimePath("runtime root clone identity")
        }
        return (destination.standardizedFileURL.path, WorkerFileIdentity(
            device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
            sizeBytes: Int64(value.st_size), changeNanoseconds: replacementStamp(value)))
    }

    private static func ensureScratchDirectory(_ directory: URL) throws {
        if mkdir(directory.path, 0o700) == 0 { return }
        var value = stat()
        guard errno == EEXIST, lstat(directory.path, &value) == 0,
              (value.st_mode & S_IFMT) == S_IFDIR, value.st_uid == geteuid(),
              value.st_mode & 0o077 == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("runtime scratch directory")
        }
    }

    private static func cloneControlWritable(
        _ template: VerifiedRuntimeArtifact, directory: URL
    ) throws -> URL {
        try ensureScratchDirectory(directory)
        let destination = directory.appendingPathComponent("control-writable.ext4")
        guard cloneOrSparseCopy(template.url.path, destination.path).result == 0,  // L06A
              chmod(destination.path, 0o600) == 0 else {
            let saved = errno
            _ = unlink(destination.path)
            _ = rmdir(directory.path)
            throw RuntimeProcessError.process("control scratch clone errno \(saved)")
        }
        return destination.standardizedFileURL
    }

    private static func clonePreparedWorkload(
        source: String, digest: String, size: Int64, directory: URL
    ) throws -> (path: String, identity: WorkerFileIdentity) {
        guard mkdir(directory.path, 0o700) == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("workload scratch directory")
        }
        let destination = directory.appendingPathComponent("workload-root.ext4")
        guard cloneOrSparseCopy(source, destination.path).result == 0,  // L06A
              chmod(destination.path, 0o600) == 0 else {
            let saved = errno
            _ = unlink(destination.path)
            _ = rmdir(directory.path)
            throw RuntimeProcessError.process("workload scratch clone errno \(saved)")
        }
        do {
            var value = stat()
            guard lstat(destination.path, &value) == 0,
                  (value.st_mode & S_IFMT) == S_IFREG,
                  value.st_uid == geteuid(), (value.st_mode & 0o777) == 0o600,
                  Int64(value.st_size) == size,
                  try fileSHA256(destination) == digest else {
                throw RuntimeProcessError.unsafeRuntimePath("workload scratch identity")
            }
            return (destination.standardizedFileURL.path, WorkerFileIdentity(
                device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
                sizeBytes: Int64(value.st_size), changeNanoseconds: replacementStamp(value)))
        } catch {
            _ = unlink(destination.path)
            _ = rmdir(directory.path)
            throw error
        }
    }

    private static func fileSHA256(_ url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.invalidConfiguration("workload scratch read")
        }
        defer { close(descriptor) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress, $0.count)
            }
            guard count >= 0 else {
                throw RuntimeProcessError.invalidConfiguration("workload scratch read")
            }
            if count == 0 { break }
            hash.update(data: Data(buffer.prefix(count)))
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func prepareDirectory(_ url: URL) throws {
        var value = stat()
        if lstat(url.path, &value) != 0 {
            guard errno == ENOENT, mkdir(url.path, 0o700) == 0 else {
                throw RuntimeProcessError.unsafeRuntimePath("runtime scratch root")
            }
            guard lstat(url.path, &value) == 0 else {
                throw RuntimeProcessError.unsafeRuntimePath("runtime scratch root")
            }
        }
        guard (value.st_mode & S_IFMT) == S_IFDIR,
              value.st_uid == geteuid(), (value.st_mode & 0o777) == 0o700 else {
            throw RuntimeProcessError.unsafeRuntimePath("runtime scratch root")
        }
    }
}
