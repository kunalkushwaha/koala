import Darwin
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
    private let bundles: RuntimeBundleStore
    private let storage: DiskStorageService
    private let policies: [String: RuntimeResolverProfilePolicy]
    private let scratchRoot: URL

    public init(
        bundles: RuntimeBundleStore, storage: DiskStorageService,
        policies: [String: RuntimeResolverProfilePolicy], scratchRoot: URL
    ) throws {
        guard !policies.isEmpty else {
            throw RuntimeProcessError.invalidConfiguration("runtime profile catalog")
        }
        let root = scratchRoot.standardizedFileURL
        guard root.path.hasPrefix("/") else {
            throw RuntimeProcessError.invalidConfiguration("runtime scratch root")
        }
        try Self.prepareDirectory(root)
        self.bundles = bundles
        self.storage = storage
        self.policies = policies
        self.scratchRoot = root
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
                == "bc994b88df46207fad7775b0eabc51947e315881" else {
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
        let disk = try await storage.acquireWritableLaunchBinding(
            vmID: request.vm.id, runID: request.run.id)
        let paths: (
            initial: VerifiedRuntimeArtifact?, initialDisk: WritableDiskLaunchBinding?,
            root: VerifiedRuntimeArtifact, writable: VerifiedRuntimeArtifact?
        )
        switch policy.profile {
        case .lean:
            guard let initial = roles["init-filesystem"],
                  let root = roles["base-filesystem"] else {
                throw RuntimeProcessError.invalidConfiguration("lean runtime roles")
            }
            paths = (initial, nil, root, nil)
        case .full:
            guard roles["root-filesystem"] != nil,
                  roles["package-lock"] != nil,
                  let root = roles["control-base-filesystem"],
                  let writable = roles["control-writable-template"] else {
                throw RuntimeProcessError.invalidConfiguration("full runtime roles")
            }
            paths = (nil, disk, root, writable)
        }

        try bundles.revalidate(artifact: kernel, in: bundle)
        if let initial = paths.initial { try bundles.revalidate(artifact: initial, in: bundle) }
        try bundles.revalidate(artifact: paths.root, in: bundle)
        if let writable = paths.writable {
            try bundles.revalidate(artifact: writable, in: bundle)
        }

        let initialPath: String
        let initialIdentity: WorkerFileIdentity
        let writablePath: String
        let writableIdentity: WorkerFileIdentity
        switch policy.profile {
        case .lean:
            let initial = paths.initial!
            initialPath = initial.url.standardizedFileURL.path
            initialIdentity = Self.identity(initial)
            writablePath = disk.url.path
            writableIdentity = Self.identity(disk.identity)
        case .full:
            initialPath = disk.url.path
            initialIdentity = Self.identity(disk.identity)
            let scratch = try Self.cloneControlWritable(
                paths.writable!, directory: scratchLayout.directory)
            writablePath = scratch.path
            writableIdentity = try WorkerFileIdentity.capture(path: scratch.path)
        }
        return WorkerLaunchPlan(
            profile: policy.profile, runtimeDigest: bundle.manifest.runtimeDigest,
            kernelPath: kernel.url.standardizedFileURL.path,
            kernelIdentity: Self.identity(kernel),
            initialFilesystemPath: initialPath,
            initialFilesystemIdentity: initialIdentity,
            rootFilesystemPath: paths.root.url.standardizedFileURL.path,
            rootFilesystemIdentity: Self.identity(paths.root),
            writableFilesystemPath: writablePath,
            writableFilesystemIdentity: writableIdentity,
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
            sizeBytes: artifact.identity.sizeBytes)
    }

    private static func identity(_ value: DiskDescriptorIdentity) -> WorkerFileIdentity {
        WorkerFileIdentity(
            device: value.device, inode: value.inode, sizeBytes: value.sizeBytes)
    }

    private static func cloneControlWritable(
        _ template: VerifiedRuntimeArtifact, directory: URL
    ) throws -> URL {
        guard mkdir(directory.path, 0o700) == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("control scratch directory")
        }
        let destination = directory.appendingPathComponent("control-writable.ext4")
        guard clonefile(template.url.path, destination.path, 0) == 0,
              chmod(destination.path, 0o600) == 0 else {
            let saved = errno
            _ = unlink(destination.path)
            _ = rmdir(directory.path)
            throw RuntimeProcessError.process("control scratch clone errno \(saved)")
        }
        return destination.standardizedFileURL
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
