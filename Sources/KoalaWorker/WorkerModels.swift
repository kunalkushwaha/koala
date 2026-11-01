import KoalaSystem
import Foundation

public enum WorkerError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidBootstrap(String)
    case incompatible(String)
    case invalidPlan(String)
    case invalidPhase(String)
    case authenticationFailed
    case replayedNonce
    case journalFull
    case backend(String)
    /// C21: the guest booted but isn't ready, and why.
    case guestNotReady(String)

    public var description: String {
        switch self {
        case .invalidBootstrap(let value): "invalid worker bootstrap: \(value)"
        case .incompatible(let value): "incompatible worker runtime: \(value)"
        case .invalidPlan(let value): "invalid worker plan: \(value)"
        case .invalidPhase(let value): "invalid worker phase: \(value)"
        case .authenticationFailed: "worker control authentication failed"
        case .replayedNonce: "worker control nonce was replayed"
        case .journalFull: "worker journal is full"
        case .backend(let value): "worker backend failed: \(value)"
        case .guestNotReady(let value): "the guest isn't ready: \(value)"
        }
    }
}

public struct WorkerProtocolVersion: Codable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public init(major: Int = 1, minor: Int = 0) { self.major = major; self.minor = minor }
}

public struct WorkerSandboxIdentity: Codable, Equatable, Sendable {
    public let mechanism: String
    public let profileSHA256: String
    public init(mechanism: String, profileSHA256: String) {
        self.mechanism = mechanism; self.profileSHA256 = profileSHA256
    }
}

public struct WorkerBootstrap: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let vmId: String
    public let runId: String
    public let workerInstanceId: String
    public let specGeneration: UInt64
    public let protocolVersion: WorkerProtocolVersion
    public let requiredFeatures: [String]
    public let runtimeDigest: String
    public let deviceProfileMajor: Int
    public let sandbox: WorkerSandboxIdentity
    public let descriptors: [String: Int]

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, vmId, runId, workerInstanceId, specGeneration
        case protocolVersion = "protocol"
        case requiredFeatures, runtimeDigest, deviceProfileMajor, sandbox, descriptors
    }

    public init(
        vmId: String, runId: String, workerInstanceId: String,
        specGeneration: UInt64, runtimeDigest: String,
        requiredFeatures: [String] = ["exec", "recovery", "execution-v1", "stream-v1"],
        descriptors: [String: Int],
        sandboxProfileSHA256: String = String(repeating: "2", count: 64)
    ) {
        self.schemaVersion = 1; self.type = "bootstrap"
        self.vmId = vmId; self.runId = runId; self.workerInstanceId = workerInstanceId
        self.specGeneration = specGeneration
        self.protocolVersion = .init(major: 1, minor: 2)
        self.requiredFeatures = requiredFeatures; self.runtimeDigest = runtimeDigest
        // L07B: this host's contract (VZ and Seatbelt on macOS; Cloud
        // Hypervisor and Landlock with seccomp on Linux).
        self.deviceProfileMajor = Int(HostPlatform.deviceProfileMajor)
        self.sandbox = .init(
            mechanism: HostPlatform.workerMechanism, profileSHA256: sandboxProfileSHA256)
        self.descriptors = descriptors
    }
}

public enum WorkerProfile: String, Codable, Sendable { case lean, full }

public struct WorkerFileIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let sizeBytes: Int64
    /// L07A: the inode change time where the host reuses inode numbers at
    /// once (Linux; nil on Darwin, so its plans are unchanged), as
    /// `RuntimeFileIdentity` has it (L01A). Every identity the resolver puts
    /// in a plan carries it on Linux; the preflight compares it when present.
    public let changeNanoseconds: Int64?

    public init(device: UInt64, inode: UInt64, sizeBytes: Int64, changeNanoseconds: Int64? = nil) {
        self.device = device
        self.inode = inode
        self.sizeBytes = sizeBytes
        self.changeNanoseconds = changeNanoseconds
    }

    public static func capture(path: String) throws -> WorkerFileIdentity {
        var value = stat()
        guard lstat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_size >= 0 else {
            throw WorkerError.invalidPlan("artifact identity")
        }
        return WorkerFileIdentity(
            device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
            sizeBytes: Int64(value.st_size), changeNanoseconds: replacementStamp(value))
    }
}

public struct WorkerVolumeFilesystem: Codable, Equatable, Sendable {
    public let path: String
    public let identity: WorkerFileIdentity
    public let destination: String
    public let readOnly: Bool

    public init(
        path: String, identity: WorkerFileIdentity,
        destination: String, readOnly: Bool
    ) {
        self.path = path; self.identity = identity
        self.destination = destination; self.readOnly = readOnly
    }
}

/// A host directory shared into the guest, copied from a grant the manager
/// revalidated for this launch. The worker re-verifies its identity.
public struct WorkerShareDirectory: Codable, Equatable, Sendable {
    public let path: String
    public let device: UInt64
    public let inode: UInt64
    public let destination: String
    public let readOnly: Bool

    public init(
        path: String, device: UInt64, inode: UInt64, destination: String, readOnly: Bool
    ) {
        self.path = path; self.device = device; self.inode = inode
        self.destination = destination; self.readOnly = readOnly
    }
}

public struct WorkerLaunchPlan: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let profile: WorkerProfile
    public let runtimeProfile: WorkerProfile
    public let platform: String
    public let runtimeDigest: String
    public let guestProtocolMinimum: WorkerProtocolVersion
    public let guestProtocolMaximum: WorkerProtocolVersion
    public let deviceProfileMajor: Int
    public let adapterCommit: String
    public let kernelPath: String
    public let kernelIdentity: WorkerFileIdentity
    public let initialFilesystemPath: String
    public let initialFilesystemIdentity: WorkerFileIdentity
    public let rootFilesystemPath: String
    public let rootFilesystemIdentity: WorkerFileIdentity
    public let controlFilesystemPath: String?
    public let controlFilesystemIdentity: WorkerFileIdentity?
    public let writableFilesystemPath: String
    public let writableFilesystemIdentity: WorkerFileIdentity
    public let volumeFilesystems: [WorkerVolumeFilesystem]?
    public let shareDirectories: [WorkerShareDirectory]?
    public let cpuCount: Int
    public let memoryMiB: Int
    public let bootTimeoutSeconds: Int
    /// L07D: Cloud Hypervisor and virtiofsd, on Linux (nil on macOS: VZ is
    /// part of the system). The manager adds them after resolving the plan.
    public private(set) var hypervisorTools: WorkerHypervisorTools?

    public init(
        profile: WorkerProfile, runtimeDigest: String, kernelPath: String,
        kernelIdentity: WorkerFileIdentity,
        initialFilesystemPath: String,
        initialFilesystemIdentity: WorkerFileIdentity,
        rootFilesystemPath: String,
        rootFilesystemIdentity: WorkerFileIdentity,
        controlFilesystemPath: String? = nil,
        controlFilesystemIdentity: WorkerFileIdentity? = nil,
        writableFilesystemPath: String,
        writableFilesystemIdentity: WorkerFileIdentity,
        volumeFilesystems: [WorkerVolumeFilesystem] = [],
        shareDirectories: [WorkerShareDirectory] = [],
        cpuCount: Int = 1, memoryMiB: Int = 384,
        bootTimeoutSeconds: Int = 30,
        guestProtocolMinimum: WorkerProtocolVersion = .init(),
        guestProtocolMaximum: WorkerProtocolVersion = .init(),
        deviceProfileMajor: Int = Int(HostPlatform.deviceProfileMajor),
        adapterCommit: String = GuestAdapter.commit,
        runtimeProfile: WorkerProfile? = nil, platform: String = HostPlatform.guest
    ) {
        self.schemaVersion = !shareDirectories.isEmpty ? 4 : volumeFilesystems.isEmpty ? 2 : 3
        self.profile = profile; self.runtimeDigest = runtimeDigest
        self.runtimeProfile = runtimeProfile ?? profile; self.platform = platform
        self.guestProtocolMinimum = guestProtocolMinimum
        self.guestProtocolMaximum = guestProtocolMaximum
        self.deviceProfileMajor = deviceProfileMajor; self.adapterCommit = adapterCommit
        self.kernelPath = kernelPath; self.kernelIdentity = kernelIdentity
        self.initialFilesystemPath = initialFilesystemPath
        self.initialFilesystemIdentity = initialFilesystemIdentity
        self.rootFilesystemPath = rootFilesystemPath
        self.rootFilesystemIdentity = rootFilesystemIdentity
        self.controlFilesystemPath = controlFilesystemPath
        self.controlFilesystemIdentity = controlFilesystemIdentity
        self.writableFilesystemPath = writableFilesystemPath
        self.writableFilesystemIdentity = writableFilesystemIdentity
        self.volumeFilesystems = volumeFilesystems.isEmpty ? nil : volumeFilesystems
        self.shareDirectories = shareDirectories.isEmpty ? nil : shareDirectories
        self.cpuCount = cpuCount; self.memoryMiB = memoryMiB
        self.bootTimeoutSeconds = bootTimeoutSeconds
    }

    /// This plan with the hypervisor's tools (L07D).
    public func withHypervisorTools(_ tools: WorkerHypervisorTools) -> WorkerLaunchPlan {
        var plan = self
        plan.hypervisorTools = tools
        return plan
    }
}

/// L07D: the pinned hypervisor programs a Linux worker starts, each with the
/// identity the manager captured; the worker checks both before boot.
public struct WorkerHypervisorTools: Codable, Equatable, Sendable {
    public let cloudHypervisorPath: String
    public let cloudHypervisorIdentity: WorkerFileIdentity
    public let virtiofsdPath: String
    public let virtiofsdIdentity: WorkerFileIdentity
    /// L07E2: koala-confine, which starts each of them under its own per-VM
    /// profile and supervises its Unix connects.
    public let confinePath: String
    public let confineIdentity: WorkerFileIdentity
    /// L07E2, testing only: the hypervisors' profiles allow every syscall
    /// (but io_uring), so that a learning run sees what they make.
    public let learning: Bool
    /// L07F2: `koala-net`, run as the VM's vhost-user network device
    /// (`--vhost-user`); only for a run with a network.
    public let networkDevicePath: String?
    public let networkDeviceIdentity: WorkerFileIdentity?

    public init(cloudHypervisorPath: String, cloudHypervisorIdentity: WorkerFileIdentity,
                virtiofsdPath: String, virtiofsdIdentity: WorkerFileIdentity,
                confinePath: String, confineIdentity: WorkerFileIdentity, learning: Bool = false,
                networkDevicePath: String? = nil, networkDeviceIdentity: WorkerFileIdentity? = nil) {
        self.cloudHypervisorPath = cloudHypervisorPath; self.cloudHypervisorIdentity = cloudHypervisorIdentity
        self.virtiofsdPath = virtiofsdPath; self.virtiofsdIdentity = virtiofsdIdentity
        self.confinePath = confinePath; self.confineIdentity = confineIdentity; self.learning = learning
        self.networkDevicePath = networkDevicePath; self.networkDeviceIdentity = networkDeviceIdentity
    }

    /// The programs at these paths, which must be executable regular files
    /// writable only by their owner (the user, or root for a package).
    public static func capture(cloudHypervisor: URL, virtiofsd: URL, confine: URL,
                               learning: Bool = false, networkDevice: URL? = nil) throws -> WorkerHypervisorTools {
        WorkerHypervisorTools(
            cloudHypervisorPath: cloudHypervisor.path, cloudHypervisorIdentity: try program(cloudHypervisor.path),
            virtiofsdPath: virtiofsd.path, virtiofsdIdentity: try program(virtiofsd.path),
            confinePath: confine.path, confineIdentity: try program(confine.path), learning: learning,
            networkDevicePath: networkDevice?.path, networkDeviceIdentity: try networkDevice.map { try program($0.path) })
    }

    /// Checks that each program is still the one captured.
    public func verify() throws {
        guard try Self.program(cloudHypervisorPath) == cloudHypervisorIdentity,
              try Self.program(virtiofsdPath) == virtiofsdIdentity,
              try Self.program(confinePath) == confineIdentity,
              try networkDevicePath.map({ try Self.program($0) }) == networkDeviceIdentity else {
            throw WorkerError.invalidPlan("hypervisor tools changed")
        }
    }

    static func program(_ path: String) throws -> WorkerFileIdentity {
        var value = stat()
        guard path.hasPrefix("/"), lstat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_mode & 0o111 != 0, value.st_mode & 0o022 == 0,
              value.st_uid == geteuid() || value.st_uid == 0 else {
            throw WorkerError.invalidPlan("hypervisor tool \(path)")
        }
        return try WorkerFileIdentity.capture(path: path)
    }
}

public struct WorkerDiskAttachment: Equatable, Sendable {
    public let path: String
    public let readOnly: Bool
}

extension WorkerLaunchPlan {
    /// Every disk image the worker attaches to VZ and its hypervisor-level
    /// access. A full VM boots read-write from its private disk.
    /// The worker and its sandbox profile both derive from this list.
    public var diskAttachments: [WorkerDiskAttachment] {
        var disks = [
            WorkerDiskAttachment(path: initialFilesystemPath, readOnly: profile == .lean),
            // Containerization strips "ro" from the container rootfs before
            // VZ and remounts it read-only in the guest, so it is attached
            // writable. The resolver always supplies a per-run clone here.
            WorkerDiskAttachment(path: rootFilesystemPath, readOnly: false),
            WorkerDiskAttachment(path: writableFilesystemPath, readOnly: false),
        ]
        if let path = controlFilesystemPath {
            disks.append(WorkerDiskAttachment(path: path, readOnly: true))
        }
        disks += (volumeFilesystems ?? []).map {
            WorkerDiskAttachment(path: $0.path, readOnly: $0.readOnly)
        }
        return disks
    }
}

public enum WorkerPhase: String, Codable, Sendable {
    case starting, ready, degraded, stopping, stopped, terminationUnknown
}

public enum WorkerControlPhase: String, Codable, Sendable {
    case starting, ready, degraded, stopping, stopped
}

public enum WorkerHelperStatus: String, Codable, Sendable {
    case starting, ready, absent, stopped
}

public struct WorkerTerminationEvidence: Codable, Equatable, Sendable {
    public let confirmed: Bool
    public let forced: Bool
    public let observedState: String
    public let serialBytes: Int
    public let serialDiscardedBytes: Int
    public init(
        confirmed: Bool, forced: Bool, observedState: String,
        serialBytes: Int, serialDiscardedBytes: Int
    ) {
        self.confirmed = confirmed; self.forced = forced
        self.observedState = observedState; self.serialBytes = serialBytes
        self.serialDiscardedBytes = serialDiscardedBytes
    }
}

public struct WorkerObservation: Codable, Equatable, Sendable {
    public let phase: WorkerPhase
    public let profile: WorkerProfile
    public let runId: String
    public let workerInstanceId: String
    public let lastJournalSequence: UInt64
    public let helperStatus: WorkerHelperStatus
    public let serialTail: Data
    public let serialDiscardedBytes: Int
    public let termination: WorkerTerminationEvidence?
}

public struct WorkerControlRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let operation: String
    public let runId: String
    public let nonce: String
    public let proof: String
    public init(operation: String, runId: String, nonce: String, proof: String) {
        self.schemaVersion = 1; self.type = "control-request"
        self.operation = operation; self.runId = runId
        self.nonce = nonce; self.proof = proof
    }
}

public struct WorkerControlResponse: Codable, Equatable, Sendable {
    public let schemaVersion = 1
    public let type = "control-response"
    public let runId: String
    public let workerInstanceId: String
    public let nonce: String
    public let proof: String
    public let protocolVersion = WorkerProtocolVersion(major: 1, minor: 2)
    public let phase: WorkerControlPhase
    public let lastJournalSequence: UInt64
    public let helperStatus: WorkerHelperStatus

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, runId, workerInstanceId, nonce, proof
        case protocolVersion = "protocol"
        case phase, lastJournalSequence, helperStatus
    }

    public init(
        runId: String, workerInstanceId: String, nonce: String, proof: String,
        phase: WorkerControlPhase, lastJournalSequence: UInt64,
        helperStatus: WorkerHelperStatus
    ) {
        self.runId = runId; self.workerInstanceId = workerInstanceId
        self.nonce = nonce; self.proof = proof; self.phase = phase
        self.lastJournalSequence = lastJournalSequence; self.helperStatus = helperStatus
    }
}

/// W17B: the workload container's cgroup figures, as the guest's vminitd
/// reports them: untrusted, numbers only (no guest-chosen text).
public struct GuestStatistics: Codable, Equatable, Sendable {
    public let available: Bool
    public let reason: String?
    public let memoryBytes: Int64?
    public let memoryLimitBytes: Int64?
    public let cpuMicroseconds: Int64?
    public let processes: Int64?

    public static let largest: UInt64 = (1 << 53) - 1

    public static func unavailable(_ reason: String) -> GuestStatistics {
        GuestStatistics(available: false, reason: reason, memoryBytes: nil, memoryLimitBytes: nil,
                        cpuMicroseconds: nil, processes: nil)
    }

    /// Checks the guest's numbers: each at most 2^53 − 1 (JSON-exact). A
    /// limit of 0 or more than that means "no limit" and is left out.
    public static func reported(
        memoryBytes: UInt64, memoryLimitBytes: UInt64, cpuMicroseconds: UInt64, processes: UInt64
    ) -> GuestStatistics {
        guard memoryBytes <= largest, cpuMicroseconds <= largest, processes <= largest else {
            return .unavailable("the guest reported an impossible value")
        }
        let limit = memoryLimitBytes == 0 || memoryLimitBytes > largest ? nil : Int64(memoryLimitBytes)
        return GuestStatistics(available: true, reason: nil, memoryBytes: Int64(memoryBytes),
                               memoryLimitBytes: limit, cpuMicroseconds: Int64(cpuMicroseconds),
                               processes: Int64(processes))
    }

    init(available: Bool, reason: String?, memoryBytes: Int64?, memoryLimitBytes: Int64?,
         cpuMicroseconds: Int64?, processes: Int64?) {
        self.available = available; self.reason = reason; self.memoryBytes = memoryBytes
        self.memoryLimitBytes = memoryLimitBytes; self.cpuMicroseconds = cpuMicroseconds
        self.processes = processes
    }

    /// The bytes a statistics proof covers: sorted keys, no whitespace.
    public var canonical: Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// W17B: the answer to a `statistics` control request. Its own type, so a
/// `status` response keeps its exact shape for every manager.
public struct WorkerStatisticsResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let workerInstanceId: String
    public let nonce: String
    public let protocolVersion: WorkerProtocolVersion
    public let guest: GuestStatistics
    public let proof: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, runId, workerInstanceId, nonce, guest, proof
        case protocolVersion = "protocol"
    }

    public init(runId: String, workerInstanceId: String, nonce: String, guest: GuestStatistics, proof: String) {
        schemaVersion = 1; type = "statistics-response"; self.runId = runId
        self.workerInstanceId = workerInstanceId; self.nonce = nonce
        protocolVersion = WorkerProtocolVersion(major: 1, minor: 2); self.guest = guest; self.proof = proof
    }
}

/// W17B: a backend that can ask its guest for the workload's figures.
public protocol GuestStatisticsReporting: Sendable {
    func guestStatistics() async -> GuestStatistics
}
