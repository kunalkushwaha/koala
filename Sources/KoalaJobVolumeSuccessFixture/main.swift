import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore
import KoalaExecution
import KoalaImage
@_spi(Testing) import KoalaJobs
import KoalaManager
import KoalaResources
@_spi(Testing) import KoalaRuntime
import KoalaRuntimeBundle
import KoalaSandboxSupport
import KoalaStorage
import KoalaWorker
import SystemPackage

private let mib: Int64 = 1_048_576
private let observedAt = "2026-10-04T00:00:00.000Z"
private let codeIdentifier = "dev.koala.job-volume-success-fixture"

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    case timeout(String)

    var description: String {
        switch self {
        case .invalid(let value): "invalid fixture: \(value)"
        case .timeout(let value): "fixture timed out: \(value)"
        }
    }
}

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct FixtureClock: JobOrchestrationClock {
    func now() -> Date { Date(timeIntervalSince1970: 2_000_000_000) }
    func sleep(until deadline: Date) async throws {}
}

private actor GatedRetryClock: JobOrchestrationClock {
    private var isOpen = false
    private var permits = 0
    private var sleepers: [CheckedContinuation<Void, Never>] = []

    nonisolated func now() -> Date { Date(timeIntervalSince1970: 2_000_000_000) }

    func sleep(until deadline: Date) async throws {
        if isOpen { return }
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            sleepers.append(continuation)
        }
    }

    func waitUntilBlocked() async {
        while sleepers.isEmpty {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func advance() {
        if sleepers.isEmpty {
            permits += 1
        } else {
            sleepers.removeFirst().resume()
        }
    }

    func open() {
        isOpen = true
        let blocked = sleepers
        sleepers.removeAll()
        for sleeper in blocked { sleeper.resume() }
    }
}

private struct FixtureSample: HostResourceSampling {
    let device: UInt64
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 32 * 1024 * mib,
            availableMemoryBytes: 30 * 1024 * mib, memoryPressure: pressure,
            filesystemCapacityBytes: 512 * 1024 * mib,
            filesystemAvailableBytes: 400 * 1024 * mib,
            filesystemDevice: device)
    }
}

private struct ReportingResolver: WorkerLaunchPlanResolving {
    let base: RuntimeBundleLaunchPlanResolver
    let errorURL: URL
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        do { return try await base.resolve(request) }
        catch {
            try? Data("\(error)\n".utf8).write(to: errorURL, options: .atomic)
            throw error
        }
    }
    func removeScratch(runID: String) async { await base.removeScratch(runID: runID) }
    func reconcileScratch(keeping runIDs: Set<String>) async {
        await base.reconcileScratch(keeping: runIDs)
    }
}

private actor ReportingRuntime: WorkerRuntimeManaging {
    let base: ProductionWorkerRuntime
    let errorURL: URL

    init(base: ProductionWorkerRuntime, errorURL: URL) {
        self.base = base; self.errorURL = errorURL
    }

    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        do { return try await base.launch(request) }
        catch {
            try? Data("\(error)\n".utf8).write(to: errorURL, options: .atomic)
            throw error
        }
    }

    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        await base.locate(recovery)
    }
    func releaseRunScratch(runID: String) async { await base.releaseRunScratch(runID: runID) }
    func reconcileScratch(keeping runIDs: Set<String>) async {
        await base.reconcileScratch(keeping: runIDs)
    }
}

private actor PreparedImagePuller: ProductionJobImagePulling {
    let expectedReference: String
    let image: ResolvedImage
    let state: StateStore

    init(expectedReference: String, image: ResolvedImage, state: StateStore) {
        self.expectedReference = expectedReference; self.image = image; self.state = state
    }

    func pullForProductionJob(
        reference: String, operationID: String
    ) async throws -> ResolvedImage {
        guard reference == expectedReference else {
            throw FixtureError.invalid("unexpected prepared image reference")
        }
        guard let prepared = image.prepared else {
            throw FixtureError.invalid("prepared image absent")
        }
        try await state.addArtifactReference(
            digest: prepared.artifactDigest, ownerKind: .operation,
            ownerID: operationID)
        return image
    }
}

private struct VolumeReport: Codable {
    let diskID: String
    let name: String
    let path: String
    let destination: String
    let readOnly: Bool
    let fileIdentity: String
    let planIdentity: WorkerFileIdentity
    let state: String
    let attachments: Int
    let liveLeases: Int
    let exists: Bool
    let result: String?
    let resultAbsent: Bool
}

private struct CaseReport: Codable {
    let profile: String
    let scenario: String
    let operationID: String
    let vmID: String
    let runID: String
    let executionID: String
    let operationState: String
    let operationErrorCode: String?
    let checkpoint: String
    let resultJSON: String
    let vmState: String
    let cleanupState: String
    let executionState: String
    let executionReason: String?
    let executionExitCode: Int32?
    let executionSignal: Int32?
    let terminationConfirmed: Bool
    let privateDiskID: String
    let privateDiskState: String
    let privateDiskAbsent: Bool
    let launchPlanSchemaVersion: Int
    let planPath: String
    let bootstrapPath: String
    let journalPath: String
    let serialPath: String
    let volumes: [VolumeReport]
    let createOperationRetained: Bool
    let startOperationRetained: Bool
    let executionOperationRetained: Bool
    let jobOperationRetained: Bool
}

private struct FixtureReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let lean: CaseReport
    let full: CaseReport
}

private struct MatrixReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let cases: [CaseReport]
}

private struct DisruptionPhaseReport: Codable {
    let phase: String
    let vmState: String
    let jobCheckpoint: String
    let jobLastError: String?
    let operationState: String
    let executionState: String
    let executionReason: String?
    let terminationConfirmed: Bool
    let runLiveLeases: Int64
    let runLiveReservationBytes: Int64
    let totalLiveReservationBytes: Int64
    let privateDiskState: String
    let privateDiskExists: Bool
    let volumeAttachments: Int
    let volumeLiveLeases: Int
    let vmSpecArtifactReferences: Int
    let runArtifactReferences: Int
    let operationArtifactReferences: Int
    let runtimeLeaseAvailable: Bool
}

private struct DisruptionReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let workerPID: Int32
    let workerStartIdentity: String
    let phases: [DisruptionPhaseReport]
    let final: CaseReport
}

private enum ReplacementBoundary: String, Codable {
    case accepted
    case executionActive = "execution-active"
    case terminationConfirmed = "termination-confirmed"
}

private struct ReplacementConfiguration: Codable {
    let schemaVersion: Int
    let boundary: ReplacementBoundary
    let identity: JobIdentity
    let writableVolumeID: String
    let readOnlyVolumeID: String
    let marker: String
}

private struct ReplacementManagerReport: Codable {
    let schemaVersion: Int
    let managerInstanceID: String
    let pid: Int32
    let boundary: ReplacementBoundary
    let recoveredRunIDs: [String]
    let checkpoint: String
    let terminal: Bool
}

private struct PressureReadyEvidence: Codable {
    let schemaVersion: Int
    let identity: JobIdentity
    let workerPID: Int32
    let workerStartIdentity: String
    let stateDatabasePath: String
    let privateDiskID: String
    let privateDiskPath: String
    let writableVolumeID: String
    let writableVolumePath: String
    let readOnlyVolumeID: String
    let readOnlyVolumePath: String
    let runtimeDirectory: String
    let marker: String
}

private struct PressureENOSPCBoundaryEvidence: Codable {
    let schemaVersion: Int
    let vmState: String
    let cleanupState: String
    let cleanupCheckpoint: String
    let cleanupAttempts: Int64
    let cleanupError: String?
    let privateDiskState: String
    let privateDiskExists: Bool
    let namedVolumeStates: [String]
    let namedVolumeAttachments: Int
    let namedVolumeLiveLeases: Int64
    let executionState: String
    let executionReason: String?
    let terminationConfirmed: Bool
    let liveReservationBytes: Int64
}

private struct PressureFinalEvidence: Codable {
    let schemaVersion: Int
    let identity: JobIdentity
    let operationState: String
    let operationErrorCode: String?
    let checkpoint: String
    let vmState: String
    let cleanupState: String
    let executionState: String
    let executionReason: String?
    let terminationConfirmed: Bool
    let privateDiskState: String
    let privateDiskExists: Bool
    let namedVolumeStates: [String]
    let namedVolumeAttachments: Int
    let namedVolumeLiveLeases: Int64
    let liveReservationBytes: Int64
}

private struct ShareEntry: Codable, Equatable {
    let type: String
    let size: Int64
    let sha256: String?
    let linkTarget: String?
    let inode: UInt64
}

private struct ShareMatrixCase: Codable {
    let profile: String
    let operationState: String
    let operationErrorCode: String?
    let executionExitCode: Int32?
    let results: [String: Int]
    let readOnlyBefore: [String: ShareEntry]
    let readOnlyAfter: [String: ShareEntry]
    let readWriteAfter: [String: ShareEntry]
    let sentinelBefore: ShareEntry
    let sentinelAfter: ShareEntry
    let sentinelName: String
    let sentinelToken: String
    let readOnlyPath: String
    let readWritePath: String
    let sentinelPath: String
    let hostOnlyNames: [String]
    let guestTexts: [String: String]
    let profileText: String
}

private struct ShareReplacementCase: Codable {
    let operationState: String
    let operationErrorCode: String?
    let runExists: Bool
    let runDirectoryExists: Bool
    let replacementEntries: [String]
    let originalEntries: [String]
}

private struct ShareMatrixReport: Codable {
    let schemaVersion: Int
    let cases: [ShareMatrixCase]
    let replacement: ShareReplacementCase
}

private struct ScratchReconcileReport: Codable {
    let schemaVersion: Int
    let scratchRoot: String
    let leftoverRunID: String
    let liveRunID: String
    let beforeRecover: [String]
    let afterRecover: [String]
    let liveRootExistedDuringRun: Bool
    let afterTermination: [String]
    let operationState: String
    let terminationConfirmed: Bool
}

private struct HungDeadlineSnapshot: Codable {
    let vmState: String
    let executionState: String?
    let executionReason: String?
    let enforcementCheckpoint: String?
    let liveReservations: Int
    let liveLeases: Int
    let attachments: Int
    let cleanupState: String?
    let privateDiskExists: Bool
}

private struct HungDeadlineCase: Codable {
    let name: String
    let identity: JobIdentity
    let workerPID: Int32
    let workerStartIdentity: String
    let hung: HungDeadlineSnapshot?
    let reattachedState: String?
    let final: HungDeadlineSnapshot
    let operationState: String
    let operationErrorCode: String?
    let observedSignal: Int32?
    let vmStoppedForEnforcement: Bool
    let finalOwnerPID: Int32?
    let runDirectory: String
}

private struct HungDeadlineReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let cases: [HungDeadlineCase]
}

private struct ShareRetentionCase: Codable {
    let name: String
    let identity: JobIdentity
    let operationState: String
    let operationErrorCode: String?
    let checkpoint: String
    let executionState: String?
    let executionReason: String?
    let privateDiskState: String
    let privateDiskPath: String
    let privateDiskExists: Bool
    let readOnlyPath: String
    let readWritePath: String
    let victimPath: String
    let readOnlyBefore: [String: ShareEntry]
    let readOnlyAfter: [String: ShareEntry]
    let readWriteAfter: [String: ShareEntry]
    let victimBefore: ShareEntry
    let victimAfter: ShareEntry
    let volumeID: String
    let volumePath: String
    let volumeState: String
    let volumeAttachments: Int
    let volumeLiveLeases: Int64
    let runDirectory: String
    let marker: String
}

private struct ShareRetentionReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let cases: [ShareRetentionCase]
}

private struct ShareLifecycleStep: Codable {
    let name: String
    let outcome: String
    let vmState: String
}

private struct ShareLifecycleReport: Codable {
    let schemaVersion: Int
    let sharePath: String
    let marker: String
    let steps: [ShareLifecycleStep]
    let readback: String?
    let markerAfterCrash: String?
    let killedWorkerPID: Int32
    let runIDs: [String]
    let inspection: ShareInspectionView
    let outsideBytes: Int64
    let outsidePath: String
    /// C09E: the private-disk marker and share marker read after a restart
    /// that followed the confirmed crash.
    let diskMarker: String?
    let diskReadbackAfterRecover: String?
    let shareReadbackAfterRecover: String?
}

private struct SandboxDecision: Codable {
    let name: String
    let operation: String
    let target: String
    let decision: String
    let expected: String
}

private struct SandboxProbeEvidence: Codable {
    let schemaVersion: Int
    let workerPID: Int32
    let workerSandboxed: Bool
    let managerSandboxed: Bool
    let holderSandboxed: Bool
    let bootstrapProfileSHA256: String
    let appliedProfileSHA256: String
    let profile: String
    let shareProfile: String
    let decisions: [SandboxDecision]
    let firstRunID: String
    let secondRunID: String
}

private struct SleepReadyEvidence: Codable {
    let schemaVersion: Int
    let identity: JobIdentity
    let deadlineAt: String
    let timeoutSeconds: Int
    let workerPID: Int32
    let workerStartIdentity: String
    let stateDatabasePath: String
    let writableVolumeID: String
    let writableVolumePath: String
    let runtimeDirectory: String
    let marker: String
    let readyClock: HostPowerEvent
}

private struct SleepJobOutcome: Codable {
    let identity: JobIdentity
    let operationState: String
    let operationErrorCode: String?
    let checkpoint: String
    let vmState: String
    let cleanupState: String
    let executionState: String
    let executionReason: String?
    let executionExitCode: Int32?
    let terminationConfirmed: Bool
    let privateDiskState: String
    let privateDiskExists: Bool
}

private struct SleepFinalEvidence: Codable {
    let schemaVersion: Int
    let expired: SleepJobOutcome
    let afterWake: SleepJobOutcome
    let enforcement: ExecutionEnforcementSnapshot
    let powerEvents: [HostPowerEvent]
    let wakeRecoveryPasses: [WakeRecoveryPass]
    let afterWakeTriggeredBy: HostPowerEvent
    let writableVolumeState: String
    let writableVolumeLiveLeases: Int64
    let liveReservationBytes: Int64
}

/// Records real power events; the handler runs on the observer's queue and
/// never blocks sleep acknowledgement.
private final class PowerEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var events: [HostPowerEvent] = []
    private var listeners: [@Sendable (HostPowerEvent) -> Void] = []

    init(url: URL) { self.url = url }

    func add(_ listener: @escaping @Sendable (HostPowerEvent) -> Void) {
        lock.withLock { listeners.append(listener) }
    }

    func record(_ event: HostPowerEvent) {
        let (snapshot, current) = lock.withLock {
            events.append(event)
            return (events, listeners)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if var data = try? encoder.encode(snapshot) {
            data.append(0x0a)
            try? data.write(to: url, options: .atomic)
            _ = chmod(url.path, 0o600)
        }
        for listener in current { listener(event) }
    }

    func all() -> [HostPowerEvent] { lock.withLock { events } }
}

private final class DisruptionCapture {
    var workerPID: Int32?
    var workerStartIdentity: String?
    var phases: [DisruptionPhaseReport] = []
}

private enum JobScenario: String, CaseIterable {
    case success
    case nonzero
    case signal
    case startFailure = "start-failure"
    case deadline
    case cancellation
    case workerDisruption = "worker-disruption"

    static let terminalMatrix: [JobScenario] = [
        .nonzero, .signal, .startFailure, .deadline, .cancellation,
    ]
}

private struct VolumeInspection: Codable {
    let result: String?
    let readOnlyWriteStatus: Int?
}

private struct PersistedArtifactFactoryState: Codable {
    let schemaVersion: Int
    let signingKey: Data
    let catalogDigest: String
    let fullRootDigest: String
    let preparedImage: ResolvedImage
}

private final class ArtifactFactory {
    let root: URL
    let f02: URL
    let f08: URL
    let busybox: URL
    let helper: URL
    let key: Curve25519.Signing.PrivateKey
    let reopened: Bool
    let keyID = "w03c2c2b2a-evidence-key"
    let leanRuntimeDigest = "sha256:" + String(repeating: "8", count: 64)
    let fullRuntimeDigest = "sha256:" + String(repeating: "9", count: 64)
    let fullImageDigest = "sha256:" + String(repeating: "a", count: 64)
    let fullFamily = "f08-full-v1"
    var preparedImage: ResolvedImage!
    var catalogDigest = ""
    var fullRootDigest = ""

    init(root: URL, f02: URL, f08: URL, busybox: URL, helper: URL) throws {
        self.root = root; self.f02 = f02; self.f08 = f08
        self.busybox = busybox; self.helper = helper
        let stateURL = root.appendingPathComponent("fixture-artifacts.json")
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let saved = try JSONDecoder().decode(
                PersistedArtifactFactoryState.self, from: Data(contentsOf: stateURL))
            guard saved.schemaVersion == 1 else {
                throw FixtureError.invalid("artifact fixture state version")
            }
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: saved.signingKey)
            catalogDigest = saved.catalogDigest
            fullRootDigest = saved.fullRootDigest
            preparedImage = saved.preparedImage
            reopened = true
            return
        }
        key = Curve25519.Signing.PrivateKey()
        reopened = false
        try Self.directory(root)
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
        try Self.directory(root.appendingPathComponent("catalogs"))
        try Self.directory(root.appendingPathComponent("catalogs/sha256"))
        try Self.directory(root.appendingPathComponent("prepared"))
        try Self.directory(root.appendingPathComponent("prepared/blobs"))
        try Self.directory(root.appendingPathComponent("prepared/blobs/sha256"))
        try publishLeanPreparedImage()
        _ = try publishRuntime(profile: .lean, digest: leanRuntimeDigest)
        let full = try publishRuntime(profile: .full, digest: fullRuntimeDigest)
        fullRootDigest = full.rootDigest!
        try publishCatalog(packageLockSHA256: full.packageLockSHA256!)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Self.file(stateURL, try encoder.encode(PersistedArtifactFactoryState(
            schemaVersion: 1, signingKey: key.rawRepresentation,
            catalogDigest: catalogDigest, fullRootDigest: fullRootDigest,
            preparedImage: preparedImage)))
    }

    /// W07C: a compatible alternate full runtime and one whose kernel cannot
    /// boot, both signed by the fixture key and recorded in `state`.
    func publishFullUpdateRuntimes(in state: StateStore) async throws
        -> (update: String, failed: String) {
        let update = "sha256:" + String(repeating: "b", count: 64)
        let failed = "sha256:" + String(repeating: "c", count: 64)
        let junk = root.appendingPathComponent("junk-kernel")
        if !FileManager.default.fileExists(atPath: junk.path) {
            try Self.file(junk, Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 131) }))
        }
        _ = try publishRuntime(profile: .full, digest: update)
        _ = try publishRuntime(profile: .full, digest: failed, kernel: junk)
        for digest in [update, failed] {
            try await state.recordArtifact(ArtifactRecord(
                digest: digest, kind: "runtime-bundle",
                relativePath: "bundles/sha256/\(digest.dropFirst(7))",
                logicalBytes: 1, verifiedAt: observedAt))
        }
        return (update, failed)
    }

    var trust: RuntimeTrustStore {
        get throws { try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]) }
    }

    func register(in state: StateStore) async throws {
        try await state.recordArtifact(ArtifactRecord(
            digest: leanRuntimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(leanRuntimeDigest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: observedAt))
        try await state.recordArtifact(ArtifactRecord(
            digest: fullRuntimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(fullRuntimeDigest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: observedAt))
        try await state.recordArtifact(ArtifactRecord(
            digest: fullRootDigest, kind: "catalog-root-ext4",
            relativePath: "bundles/sha256/\(fullRuntimeDigest.dropFirst(7))/blobs/sha256/\(fullRootDigest.dropFirst(7))",
            logicalBytes: try Self.fileSize(
                f08.appendingPathComponent("root-8192.ext4")),
            verifiedAt: observedAt))
        let prepared = preparedImage.prepared!
        try await state.recordArtifact(ArtifactRecord(
            digest: prepared.artifactDigest, kind: "prepared-ext4",
            relativePath: "prepared/blobs/sha256/\(prepared.artifactDigest.dropFirst(7))",
            logicalBytes: prepared.logicalBytes, verifiedAt: observedAt))
    }

    private func publishLeanPreparedImage() throws {
        let stage = root.appendingPathComponent("prepared-workload.ext4")
        let formatter = try EXT4.Formatter(
            FilePath(stage.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        for (path, source) in [("/bin/busybox", busybox), ("/bin/sh", busybox)] {
            let stream = InputStream(url: source)!; stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close()
        let hex = try Self.hashFile(stage)
        let target = root.appendingPathComponent("prepared/blobs/sha256/\(hex)")
        guard rename(stage.path, target.path) == 0, chmod(target.path, 0o400) == 0 else {
            throw FixtureError.invalid("publish prepared workload errno \(errno)")
        }
        var status = stat()
        guard lstat(target.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        preparedImage = ResolvedImage(
            reference: "fixture/lean", manifestDigest: "sha256:" + String(repeating: "c", count: 64),
            configDigest: "sha256:" + String(repeating: "d", count: 64),
            layerDigests: ["sha256:" + String(repeating: "e", count: 64)],
            compressedBytes: 4096,
            prepared: PreparedImageInfo(
                cacheKey: "fixture", artifactDigest: "sha256:\(hex)",
                logicalBytes: Int64(status.st_size),
                allocatedBytes: Int64(status.st_blocks) * 512,
                builderVersion: DiskStorageService.builderVersion,
                formatVersion: DiskStorageService.formatVersion))
    }

    private func publishRuntime(
        profile: WorkerProfile, digest: String, kernel: URL? = nil
    ) throws -> (rootDigest: String?, packageLockSHA256: String?) {
        let bundle = root.appendingPathComponent("bundles/sha256/\(digest.dropFirst(7))")
        try Self.directory(bundle); try Self.directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(blobs)
        let sources: [(String, URL)] = profile == .lean ? [
            ("kernel", f02.appendingPathComponent("vmlinux.container")),
            ("init-filesystem", f02.appendingPathComponent("init.ext4")),
            ("base-filesystem", try makeLeanControl()),
        ] : [
            ("kernel", kernel ?? f08.appendingPathComponent("vmlinux.container")),
            ("root-filesystem", f08.appendingPathComponent("root-8192.ext4")),
            ("package-lock", f08.appendingPathComponent("package-lock.txt")),
            ("control-base-filesystem", f02.appendingPathComponent("base.ext4")),
            ("control-writable-template", f02.appendingPathComponent("writable.ext4")),
        ]
        var descriptors: [RuntimeArtifactDescriptor] = []
        var rootDigest: String?, packageLock: String?
        for (role, source) in sources {
            let hash = try Self.hashFile(source)
            let size = try Self.fileSize(source)
            let destination = blobs.appendingPathComponent(hash)
            if !FileManager.default.fileExists(atPath: destination.path) {
                guard clonefile(source.path, destination.path, 0) == 0,
                      chmod(destination.path, 0o600) == 0 else {
                    throw FixtureError.invalid("clone runtime artifact errno \(errno)")
                }
            }
            descriptors.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: size))
            if role == "root-filesystem" { rootDigest = "sha256:\(hash)" }
            if role == "package-lock" { packageLock = hash }
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest,
            profileFamily: profile == .lean ? .lean : .full,
            // MAC09 (R05B2 on the Mac): KOALA_FIXTURE_GUEST_PROTOCOL_MINOR=1 declares
            // protocol 1.1 ("has koala-init"), for runtimes whose images carry it.
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0),
                maximum: .init(major: 1, minor: ProcessInfo.processInfo
                    .environment["KOALA_FIXTURE_GUEST_PROTOCOL_MINOR"] == "1" ? 1 : 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: "bc994b88df46207fad7775b0eabc51947e315881",
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: descriptors, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: profile == .lean ? "w03c2c2b2a-lean-v1" : fullFamily)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), data)
        try Self.file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.hash(data),
                signatureBase64: try key.signature(for: data).base64EncodedString())))
        return (rootDigest, packageLock)
    }

    private func makeLeanControl() throws -> URL {
        let target = root.appendingPathComponent("lean-control.ext4")
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let formatter = try EXT4.Formatter(
            FilePath(target.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        // S01B2B: test-only static binaries (colon-separated paths) are added
        // under /usr/local/bin; lean workloads run from this filesystem.
        let extras = (ProcessInfo.processInfo.environment["KOALA_FIXTURE_LEAN_EXTRAS"] ?? "")
            .split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        // W09A2B: guest agents (koala-transfer) go under /usr/local/sbin.
        let agents = (ProcessInfo.processInfo.environment["KOALA_FIXTURE_LEAN_SBIN"] ?? "")
            .split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        for (path, source) in [
            ("/bin/busybox", busybox), ("/bin/sh", busybox),
            ("/usr/local/sbin/koala-exec-status", helper),
        ] + extras.map({ ("/usr/local/bin/\($0.lastPathComponent)", $0) })
            + agents.map({ ("/usr/local/sbin/\($0.lastPathComponent)", $0) }) {
            let stream = InputStream(url: source)!; stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close(); guard chmod(target.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        return target
    }

    private func publishCatalog(packageLockSHA256: String) throws {
        let object: [String: Any] = [
            "schemaVersion": 1, "catalogId": "fixture-full", "catalogVersion": 1,
            "platform": "linux/arm64", "profile": "full",
            "imageDigest": fullImageDigest, "runtimeFamily": fullFamily,
            "resources": [
                "vcpus": 2, "memoryMiB": 1024, "diskMiB": 8192,
                "measured": true, "status": "selected-default",
            ],
            "provenance": [
                "sourceReference": "fixture://f08/ubuntu-24.04",
                "packageLockSHA256": packageLockSHA256,
            ],
        ]
        let data = try Self.canonical(object)
        catalogDigest = "sha256:" + Self.hash(data)
        let entry = root.appendingPathComponent(
            "catalogs/sha256/\(catalogDigest.dropFirst(7))")
        try Self.directory(entry)
        try Self.file(entry.appendingPathComponent("manifest.json"), data)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Self.file(entry.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.hash(data),
                signatureBase64: try key.signature(for: data).base64EncodedString())))
    }

    private static func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hashFile(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let data = try handle.read(upToCount: 8 << 20) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        var value = stat(); guard lstat(url.path, &value) == 0 else { throw POSIXError(.ENOENT) }
        return Int64(value.st_size)
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }

    private static func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]),
              chmod(url.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
    }
}

private struct FixtureEnvironment {
    let stateRoot: URL
    let state: StateStore
    let storage: DiskStorageService
    let admission: ResourceAdmissionController
    let lifecycle: LifecycleManager
    let productionRuntime: ProductionWorkerRuntime
    let cleanup: JobCleanupCoordinator
    let enforcer: ExecutionEnforcer
    let budget: ResourceBudget
    let leanResolver: OCIProductionJobArtifactResolver
    let fullResolver: CatalogProductionJobArtifactResolver
    let leanRuntimeDigest: String
    /// W07B1: the same lean artifacts for environment and service VMs.
    let environmentResolver: OCIProductionJobArtifactResolver
}

private struct GatedProductionJobComponents: ProductionJobComponents {
    let base: LocalProductionJobComponents
    let output: URL
    let boundary: ReplacementBoundary

    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        try await base.resolveArtifacts(intent)
    }
    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws { try await base.admitPreparation(intent, artifacts: artifacts) }
    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot { try await base.ensureVM(intent, artifacts: artifacts) }
    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts, vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        try await base.ensureStorage(intent, artifacts: artifacts, vm: vm)
    }
    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        let observation = try await base.startOrObserve(
            intent, artifacts: artifacts, vm: vm, writableDisk: writableDisk)
        if boundary == .executionActive, observation.phase == .active {
            try await waitAtGate("execution-active")
        }
        return observation
    }
    func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        try await base.requestCancellation(intent)
    }
    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        try await base.ensureTermination(intent, cause: cause)
    }
    func ensureCleanup(
        _ intent: JobIntentSnapshot, termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        if boundary == .terminationConfirmed {
            try await waitAtGate("termination-confirmed")
        }
        return try await base.ensureCleanup(intent, termination: termination)
    }

    private func waitAtGate(_ value: String) async throws {
        let reached = output.appendingPathComponent("manager-gate-reached")
        let release = output.appendingPathComponent("manager-gate-release")
        if !FileManager.default.fileExists(atPath: reached.path) {
            try Data("\(value)\n".utf8).write(to: reached, options: .atomic)
            guard chmod(reached.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        }
        while !FileManager.default.fileExists(atPath: release.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

private actor PressureCleanupGate {
    let controlRoot: URL
    let state: StateStore
    let storage: DiskStorageService
    let cleanup: JobCleanupCoordinator
    let privateDiskID: String
    let volumeIDs: [String]
    private var completed = false

    init(
        controlRoot: URL, state: StateStore, storage: DiskStorageService,
        cleanup: JobCleanupCoordinator, privateDiskID: String, volumeIDs: [String]
    ) {
        self.controlRoot = controlRoot
        self.state = state
        self.storage = storage
        self.cleanup = cleanup
        self.privateDiskID = privateDiskID
        self.volumeIDs = volumeIDs
    }

    func cross(_ intent: JobIntentSnapshot) async throws {
        if completed { return }
        try Self.signal(controlRoot.appendingPathComponent("cleanup-gate-reached"))
        try await Self.wait(for: controlRoot.appendingPathComponent("enospc-ready"))
        await cleanup.processNow(vmID: intent.identity.vmID)

        let vm = try await state.vm(id: intent.identity.vmID)
        guard let cleanupIntent = try await state.cleanupIntent(vmID: intent.identity.vmID) else {
            throw FixtureError.invalid("cleanup intent missing after ENOSPC attempt")
        }
        let privateDisk = try await state.disk(id: privateDiskID)
        let root = await storage.root
        let privatePath = root.appendingPathComponent(privateDisk.relativePath)
        var volumes: [DiskSnapshot] = []
        for id in volumeIDs { volumes.append(try await state.disk(id: id)) }
        let execution = try await state.execution(id: intent.identity.executionID)
        let run = try await state.run(id: intent.identity.runID)
        let reservations = try await state.resourceReservations()
        try Self.write(PressureENOSPCBoundaryEvidence(
            schemaVersion: 1, vmState: vm.observedState.rawValue,
            cleanupState: cleanupIntent.state,
            cleanupCheckpoint: cleanupIntent.checkpoint,
            cleanupAttempts: cleanupIntent.attemptCount,
            cleanupError: cleanupIntent.lastError,
            privateDiskState: privateDisk.state.rawValue,
            privateDiskExists: FileManager.default.fileExists(atPath: privatePath.path),
            namedVolumeStates: volumes.map { $0.state.rawValue },
            namedVolumeAttachments: volumes.reduce(0) { $0 + $1.attachments.count },
            namedVolumeLiveLeases: volumes.reduce(Int64(0)) {
                $0 + Int64($1.liveLeaseCount)
            },
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            liveReservationBytes: reservations.guestMemoryBytes
                + reservations.hostOverheadBytes + reservations.preparationBytes
                + reservations.diskGrowthBytes),
            to: controlRoot.appendingPathComponent("enospc-boundary.json"))

        try await Self.wait(for: controlRoot.appendingPathComponent("pressure-released"))
        try await cleanup.start()
        completed = true
    }

    private static func wait(for url: URL) async throws {
        for _ in 0..<4_800 {
            if FileManager.default.fileExists(atPath: url.path) { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw FixtureError.timeout(url.lastPathComponent)
    }

    private static func signal(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data("ready\n".utf8).write(to: url, options: .atomic)
            guard chmod(url.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        }
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value); data.append(0x0a)
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
    }
}

/// Replaces a share source after the VM (and its grants) exist and before
/// the run starts, as a same-UID host process could.
private struct ShareReplacingJobComponents: ProductionJobComponents {
    let base: LocalProductionJobComponents
    let source: URL
    let replaced = ReplacementFlag()

    final class ReplacementFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func once() -> Bool { lock.withLock { defer { done = true }; return !done } }
    }

    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        try await base.resolveArtifacts(intent)
    }
    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws { try await base.admitPreparation(intent, artifacts: artifacts) }
    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot { try await base.ensureVM(intent, artifacts: artifacts) }
    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts, vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        try await base.ensureStorage(intent, artifacts: artifacts, vm: vm)
    }
    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        if replaced.once() {
            try FileManager.default.moveItem(
                at: source, to: source.deletingLastPathComponent()
                    .appendingPathComponent("replaced-away"))
            try FileManager.default.createDirectory(
                at: source, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        return try await base.startOrObserve(
            intent, artifacts: artifacts, vm: vm, writableDisk: writableDisk)
    }
    func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        try await base.requestCancellation(intent)
    }
    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        try await base.ensureTermination(intent, cause: cause)
    }
    func ensureCleanup(
        _ intent: JobIntentSnapshot, termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        try await base.ensureCleanup(intent, termination: termination)
    }
}

private struct PressureProductionJobComponents: ProductionJobComponents {
    let base: LocalProductionJobComponents
    let gate: PressureCleanupGate

    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        try await base.resolveArtifacts(intent)
    }
    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws { try await base.admitPreparation(intent, artifacts: artifacts) }
    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot { try await base.ensureVM(intent, artifacts: artifacts) }
    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts, vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        try await base.ensureStorage(intent, artifacts: artifacts, vm: vm)
    }
    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        try await base.startOrObserve(
            intent, artifacts: artifacts, vm: vm, writableDisk: writableDisk)
    }
    func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        try await base.requestCancellation(intent)
    }
    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        try await base.ensureTermination(intent, cause: cause)
    }
    func ensureCleanup(
        _ intent: JobIntentSnapshot, termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        try await gate.cross(intent)
        return try await base.ensureCleanup(intent, termination: termination)
    }
}

private struct Runner {
    let output: URL
    let f02: URL
    let f08: URL
    let busybox: URL
    let helper: URL
    let executable: URL
    let runtimeRoot: URL

    private func environment(
        deferLifecycleCleanup: Bool = false,
        primaryPollNanoseconds: UInt64 = 1_000_000_000
    ) async throws -> FixtureEnvironment {
        if !FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.createDirectory(
                at: output, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        guard chmod(output.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        let stateRoot = output.appendingPathComponent("state")
        let storageRoot = output.appendingPathComponent("storage")
        let artifactRoot = output.appendingPathComponent("artifacts")
        let factory = try ArtifactFactory(
            root: artifactRoot, f02: f02, f08: f08,
            busybox: busybox, helper: helper)
        let state = try StateStore(root: stateRoot, managerID: "w03c2c2b2a-fixture")
        let storage = try DiskStorageService(root: storageRoot, state: state)
        if !factory.reopened { try await factory.register(in: state) }
        let bundles = try RuntimeBundleStore(root: artifactRoot, trustStore: factory.trust)
        let runtimeResolver = try RuntimeBundleLaunchPlanResolver(
            state: state, bundles: bundles, storage: storage,
            policies: [
                "lean": RuntimeResolverProfilePolicy(
                    profile: .lean,
                    capabilities: RuntimeHostCapabilities(profileFamily: .lean),
                    bootTimeoutSeconds: 30),
                "full": RuntimeResolverProfilePolicy(
                    profile: .full,
                    capabilities: RuntimeHostCapabilities(
                        profileFamily: .full,
                        additionalArtifactRoles: [
                            "control-base-filesystem", "control-writable-template",
                        ]),
                    bootTimeoutSeconds: 90),
            ],
            scratchRoot: output.appendingPathComponent("scratch"),
            preparedImageRoot: artifactRoot)
        let productionRuntime = try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: executable,
                codeIdentifier: codeIdentifier),
            resolver: ReportingResolver(
                base: runtimeResolver,
                errorURL: output.appendingPathComponent("launch-resolver-error.txt")))
        let runtime = ReportingRuntime(
            base: productionRuntime,
            errorURL: output.appendingPathComponent("worker-launch-error.txt"))
        var storageStatus = stat()
        guard lstat(storageRoot.path, &storageStatus) == 0 else { throw POSIXError(.ENOENT) }
        let budget = ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
            minimumDiskReserveBytes: 0, diskReservePercent: 0,
            leanOverheadBytes: 64 * mib, fullOverheadBytes: 64 * mib,
            jobGrowthBytes: 64 * mib, persistentGrowthBytes: 64 * mib,
            maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
            sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
            pressureStopDeadlineSeconds: 5)
        let admission = try ResourceAdmissionController(
            store: state, root: storageRoot,
            sampler: FixtureSample(device: UInt64(storageStatus.st_dev)), budget: budget)
        let cleanup = JobCleanupCoordinator(store: state, storage: storage)
        let primary = PrimaryExecutionCoordinator(
            store: state,
            metadata: FixedImageProcessMetadataProvider(
                ImageProcessMetadata(process: OCIProcessConfiguration())))
        let lifecycle = LifecycleManager(
            store: state, admission: admission, runtime: runtime, primary: primary,
            cleanup: deferLifecycleCleanup ? nil : cleanup,
            configuration: ManagerConfiguration(
                readinessAttempts: 800, readinessPollNanoseconds: 50_000_000,
                primaryPollNanoseconds: primaryPollNanoseconds))

        let leanResolver = try OCIProductionJobArtifactResolver(
            state: state,
            images: PreparedImagePuller(
                expectedReference: "fixture/lean", image: factory.preparedImage,
                state: state),
            bundles: bundles, defaultRuntimeDigests: ["lean": factory.leanRuntimeDigest],
            storageRoot: storageRoot)
        let fullResolver = try CatalogProductionJobArtifactResolver(
            state: state,
            catalogs: CatalogEntryStore(root: artifactRoot, trustStore: factory.trust),
            bundles: bundles, catalogDigests: ["fixture-full": factory.catalogDigest],
            runtimeDigestsByFamily: [factory.fullFamily: factory.fullRuntimeDigest],
            storageRoot: storageRoot)
        let environmentResolver = try OCIProductionJobArtifactResolver(
            state: state,
            images: PreparedImagePuller(
                expectedReference: "fixture/lean", image: factory.preparedImage,
                state: state),
            bundles: bundles, defaultRuntimeDigests: ["lean": factory.leanRuntimeDigest],
            storageRoot: storageRoot, modes: [.environment, .service])
        return FixtureEnvironment(
            stateRoot: stateRoot, state: state, storage: storage,
            admission: admission, lifecycle: lifecycle,
            productionRuntime: productionRuntime, cleanup: cleanup,
            enforcer: ExecutionEnforcer(store: state, lifecycle: lifecycle),
            budget: budget, leanResolver: leanResolver, fullResolver: fullResolver,
            leanRuntimeDigest: factory.leanRuntimeDigest,
            environmentResolver: environmentResolver)
    }

    func prepareReplacement(boundary: ReplacementBoundary) async throws
        -> ReplacementConfiguration
    {
        let environment = try await environment(deferLifecycleCleanup: true)
        let token = UUID().uuidString.lowercased()
        let writable = try await createVolume(
            name: "replacement-rw-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let readOnly = try await createVolume(
            name: "replacement-ro-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let marker = "koala-manager-replacement-\(boundary.rawValue)"
        let object: [String: Any] = [
            "name": "replacement-\(boundary.rawValue)-\(token.prefix(8))",
            "mode": "job", "profile": "lean",
            "image": [
                "kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64",
            ],
            "runtime": ["bundleDigest": environment.leanRuntimeDigest],
            "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            "process": [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [
                    "echo \(marker) > /rw/result || exit 11; "
                        + "sh -c 'echo denied > /ro/result'; status=$?; "
                        + "echo $status > /rw/ro-write-status; test $status -ne 0 || exit 12; "
                        + "/bin/busybox sync",
                ],
            ],
            "volumes": [
                ["name": writable.disk.name!, "destination": "/rw", "readOnly": false],
                ["name": readOnly.disk.name!, "destination": "/ro", "readOnly": true],
            ],
        ]
        let parsed = try ConfigurationParser.validateVMSpec(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: UUID().uuidString.lowercased(), runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await environment.state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: parsed.canonicalData,
            requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
        let configuration = ReplacementConfiguration(
            schemaVersion: 1, boundary: boundary, identity: identity,
            writableVolumeID: writable.disk.id, readOnlyVolumeID: readOnly.disk.id,
            marker: marker)
        try Self.write(configuration, to: output.appendingPathComponent("replacement.json"))
        return configuration
    }

    func runReplacementManager() async throws {
        let configuration = try JSONDecoder().decode(
            ReplacementConfiguration.self,
            from: Data(contentsOf: output.appendingPathComponent("replacement.json")))
        guard configuration.schemaVersion == 1 else {
            throw FixtureError.invalid("replacement configuration version")
        }
        let environment = try await environment(deferLifecycleCleanup: true)
        let recovered = await environment.lifecycle.recover()
        try await environment.enforcer.rescan()
        try await environment.cleanup.start()
        let components = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.leanResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget)
        let backend = ProductionJobBackend(
            store: environment.state,
            components: GatedProductionJobComponents(
                base: components, output: output, boundary: configuration.boundary),
            clock: FixtureClock())
        let coordinator = JobOrchestrationCoordinator(
            store: environment.state, backend: backend, clock: FixtureClock())
        let instance = UUID().uuidString.lowercased()
        try await publishManagerReport(
            instance: instance, configuration: configuration,
            recovered: recovered.map(\.runID), terminal: false,
            state: environment.state)
        if configuration.boundary == .accepted {
            let reached = output.appendingPathComponent("manager-gate-reached")
            let release = output.appendingPathComponent("manager-gate-release")
            if !FileManager.default.fileExists(atPath: reached.path) {
                try Data("accepted\n".utf8).write(to: reached, options: .atomic)
                guard chmod(reached.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
            }
            while !FileManager.default.fileExists(atPath: release.path) {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await coordinator.start()
        while true {
            let intent = try await environment.state.jobIntent(
                operationID: configuration.identity.operationID)
            if intent.state == "done" {
                await coordinator.waitUntilIdle()
                try await publishManagerReport(
                    instance: instance, configuration: configuration,
                    recovered: recovered.map(\.runID), terminal: true,
                    state: environment.state)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func runPressure(controlRoot: URL) async throws -> PressureFinalEvidence {
        guard FileManager.default.fileExists(atPath: controlRoot.path),
              chmod(controlRoot.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        let environment = try await environment(
            deferLifecycleCleanup: true, primaryPollNanoseconds: 60_000_000_000)
        try await environment.cleanup.start()
        let token = UUID().uuidString.lowercased()
        let writable = try await createVolume(
            name: "pressure-rw-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let readOnly = try await createVolume(
            name: "pressure-ro-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let marker = "koala-pressure-\(token.prefix(8))"
        let command = "echo \(marker) > /rw/result || exit 11; "
            + "sh -c 'echo denied > /ro/result'; status=$?; "
            + "echo $status > /rw/ro-write-status; test $status -ne 0 || exit 12; "
            + "/bin/busybox sync; exec /bin/busybox sleep 300"
        let object: [String: Any] = [
            "name": "pressure-\(token.prefix(8))", "mode": "job", "profile": "lean",
            "image": [
                "kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64",
            ],
            "runtime": ["bundleDigest": environment.leanRuntimeDigest],
            "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            "process": ["entrypoint": ["/bin/sh", "-c"], "arguments": [command]],
            "volumes": [
                ["name": writable.disk.name!, "destination": "/rw", "readOnly": false],
                ["name": readOnly.disk.name!, "destination": "/ro", "readOnly": true],
            ],
        ]
        let parsed = try ConfigurationParser.validateVMSpec(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: UUID().uuidString.lowercased(), runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await environment.state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: parsed.canonicalData,
            requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
        let base = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.leanResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget)
        let gate = PressureCleanupGate(
            controlRoot: controlRoot, state: environment.state,
            storage: environment.storage, cleanup: environment.cleanup,
            privateDiskID: identity.writableDiskID,
            volumeIDs: [writable.disk.id, readOnly.disk.id])
        let retryClock = GatedRetryClock()
        let backend = ProductionJobBackend(
            store: environment.state,
            components: PressureProductionJobComponents(base: base, gate: gate),
            clock: retryClock)
        let coordinator = JobOrchestrationCoordinator(
            store: environment.state, backend: backend, clock: retryClock)
        await coordinator.schedule(operationID: identity.operationID)

        var running = false
        for _ in 0..<2_400 {
            let intent = try await environment.state.jobIntent(
                operationID: identity.operationID)
            if intent.checkpoint == "execution-active",
               let execution = try? await environment.state.execution(id: identity.executionID),
               execution.state == .running {
                running = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard running else { throw FixtureError.timeout("pressure job running") }
        await retryClock.waitUntilBlocked()
        let process = try await environment.productionRuntime.inspect(runID: identity.runID)
        let run = try await environment.state.run(id: identity.runID)
        guard process.pid == run.ownerPID,
              process.processStartIdentity == run.ownerStartIdentity else {
            throw FixtureError.invalid("pressure worker identity")
        }
        let storageRoot = await environment.storage.root
        let privateDisk = try await environment.state.disk(id: identity.writableDiskID)
        let writableCurrent = try await environment.state.disk(id: writable.disk.id)
        let readOnlyCurrent = try await environment.state.disk(id: readOnly.disk.id)
        let layout = try RuntimeLayout(root: runtimeRoot, runID: identity.runID)
        try Self.write(PressureReadyEvidence(
            schemaVersion: 1, identity: identity,
            workerPID: process.pid, workerStartIdentity: process.processStartIdentity,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            privateDiskID: privateDisk.id,
            privateDiskPath: storageRoot.appendingPathComponent(privateDisk.relativePath).path,
            writableVolumeID: writableCurrent.id,
            writableVolumePath: storageRoot.appendingPathComponent(
                writableCurrent.relativePath).path,
            readOnlyVolumeID: readOnlyCurrent.id,
            readOnlyVolumePath: storageRoot.appendingPathComponent(
                readOnlyCurrent.relativePath).path,
            runtimeDirectory: layout.directory.path, marker: marker),
            to: controlRoot.appendingPathComponent("pressure-ready.json"))
        try await Self.waitForFile(controlRoot.appendingPathComponent("pressure-trigger"))

        var rootStatus = stat()
        guard lstat(storageRoot.path, &rootStatus) == 0 else { throw POSIXError(.ENOENT) }
        let responder = LifecyclePressureResponder()
        responder.install(environment.lifecycle)
        let pressureBudget = ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
            minimumDiskReserveBytes: 96 * mib, diskReservePercent: 0,
            leanOverheadBytes: 64 * mib, fullOverheadBytes: 64 * mib,
            jobGrowthBytes: 64 * mib, persistentGrowthBytes: 64 * mib,
            maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
            sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
            pressureStopDeadlineSeconds: 20)
        let pressure = try ResourceAdmissionController(
            store: environment.state, root: storageRoot,
            sampler: DarwinResourceSampler(), responder: responder, budget: pressureBudget)
        let pressureReport = try await pressure.inspectPressure(
            expectedFilesystemDevice: UInt64(rootStatus.st_dev))
        try Self.write(
            pressureReport, to: controlRoot.appendingPathComponent("pressure-report.json"))
        await retryClock.open()
        guard pressureReport.disk == .critical,
              pressureReport.overall == .critical,
              pressureReport.actions.count == 1,
              pressureReport.actions[0].runID == identity.runID,
              pressureReport.actions[0].result == .confirmed else {
            throw FixtureError.invalid("real disk pressure did not confirm exact run")
        }
        try await Self.waitForFile(
            controlRoot.appendingPathComponent("enospc-boundary.json"))

        var terminal: JobIntentSnapshot?
        for _ in 0..<4_800 {
            let intent = try await environment.state.jobIntent(
                operationID: identity.operationID)
            if intent.state == "done" { terminal = intent; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let terminal else { throw FixtureError.timeout("pressure cleanup recovery") }
        await coordinator.waitUntilIdle()
        let operation = try await environment.state.operation(id: identity.operationID)
        let vm = try await environment.state.vm(id: identity.vmID)
        let execution = try await environment.state.execution(id: identity.executionID)
        let finalRun = try await environment.state.run(id: identity.runID)
        let finalPrivate = try await environment.state.disk(id: identity.writableDiskID)
        var finalVolumes: [DiskSnapshot] = []
        for id in [writable.disk.id, readOnly.disk.id] {
            finalVolumes.append(try await environment.state.disk(id: id))
        }
        let reservations = try await environment.state.resourceReservations()
        let final = PressureFinalEvidence(
            schemaVersion: 1, identity: identity,
            operationState: operation.state.rawValue,
            operationErrorCode: operation.errorCode, checkpoint: terminal.checkpoint,
            vmState: vm.observedState.rawValue, cleanupState: vm.cleanupState ?? "missing",
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            terminationConfirmed: finalRun.terminationConfirmedAt != nil,
            privateDiskState: finalPrivate.state.rawValue,
            privateDiskExists: FileManager.default.fileExists(
                atPath: storageRoot.appendingPathComponent(finalPrivate.relativePath).path),
            namedVolumeStates: finalVolumes.map { $0.state.rawValue },
            namedVolumeAttachments: finalVolumes.reduce(0) { $0 + $1.attachments.count },
            namedVolumeLiveLeases: finalVolumes.reduce(Int64(0)) {
                $0 + Int64($1.liveLeaseCount)
            },
            liveReservationBytes: reservations.guestMemoryBytes
                + reservations.hostOverheadBytes + reservations.preparationBytes
                + reservations.diskGrowthBytes)
        try Self.write(final, to: controlRoot.appendingPathComponent("pressure-final.json"))
        return final
    }

    /// C09D: per-run scratch is removed after confirmed termination, and
    /// recovery removes leftovers while keeping live runs' scratch.
    func runScratchReconcile() async throws -> ScratchReconcileReport {
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let scratchRoot = output.appendingPathComponent("scratch", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: scratchRoot, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let leftover = "left-\(UUID().uuidString.lowercased().prefix(8))"
        let leftoverDirectory = scratchRoot.appendingPathComponent(leftover, isDirectory: true)
        try Self.directory(leftoverDirectory)
        try Data(count: 4096).write(to: leftoverDirectory.appendingPathComponent("workload-root.ext4"))
        func listing() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)) ?? []).sorted()
        }
        let identity = try await acceptSleepJob(
            environment: environment, name: "scratch-\(leftover.suffix(8))",
            process: ["entrypoint": ["/bin/sh", "-c"], "arguments": ["exec sleep 600"]],
            volumes: [])
        let components = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.leanResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget)
        let coordinator = JobOrchestrationCoordinator(
            store: environment.state,
            backend: ProductionJobBackend(store: environment.state, components: components))
        await coordinator.schedule(operationID: identity.operationID)
        var running = false
        for _ in 0..<4_800 {
            if let execution = try? await environment.state.execution(id: identity.executionID),
               execution.state == .running { running = true; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard running else { throw FixtureError.timeout("scratch job running") }
        let beforeRecover = listing()
        _ = await environment.lifecycle.recover()
        let afterRecover = listing()
        let liveRoot = scratchRoot.appendingPathComponent(identity.runID)
            .appendingPathComponent("workload-root.ext4")
        let liveRootExisted = FileManager.default.fileExists(atPath: liveRoot.path)
        _ = try await environment.state.requestOperationCancellation(id: identity.operationID)
        await coordinator.operationCancellationRequested(id: identity.operationID)
        var intent = try await environment.state.jobIntent(operationID: identity.operationID)
        for _ in 0..<4_800 where intent.state != "done" {
            try await Task.sleep(for: .milliseconds(25))
            intent = try await environment.state.jobIntent(operationID: identity.operationID)
        }
        await coordinator.waitUntilIdle()
        let operation = try await environment.state.operation(id: identity.operationID)
        let run = try await environment.state.run(id: identity.runID)
        let report = ScratchReconcileReport(
            schemaVersion: 1, scratchRoot: scratchRoot.path, leftoverRunID: leftover,
            liveRunID: identity.runID, beforeRecover: beforeRecover, afterRecover: afterRecover,
            liveRootExistedDuringRun: liveRootExisted, afterTermination: listing(),
            operationState: operation.state.rawValue,
            terminationConfirmed: run.terminationConfirmedAt != nil)
        try Self.write(report, to: output.appendingPathComponent("scratch-reconcile.json"))
        return report
    }

    /// W03C2C3F: deadlines that fire while control is hung or ignored.
    func runHungDeadline() async throws -> HungDeadlineReport {
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let storageRoot = await environment.storage.root
        func snapshot(_ identity: JobIdentity, volumeID: String) async throws -> HungDeadlineSnapshot {
            let state = environment.state
            let vm = try await state.vm(id: identity.vmID)
            let execution = try? await state.execution(id: identity.executionID)
            let enforcement = try await state.executionEnforcement(executionID: identity.executionID)
            let reservations = try await state.resourceReservations().runs
                .filter { $0.runID == identity.runID }.count
            let disk = try? await state.disk(id: identity.writableDiskID)
            let path = disk.map { storageRoot.appendingPathComponent($0.relativePath).path } ?? ""
            let volume = try await state.disk(id: volumeID)
            let leases = (disk?.liveLeaseCount ?? 0) + volume.liveLeaseCount
            let attachments = volume.attachments.filter { $0.vmID == identity.vmID }.count
            return HungDeadlineSnapshot(
                vmState: vm.observedState.rawValue, executionState: execution?.state.rawValue,
                executionReason: execution?.reason?.rawValue,
                enforcementCheckpoint: enforcement?.checkpoint.rawValue,
                liveReservations: reservations, liveLeases: leases, attachments: attachments,
                cleanupState: try await state.cleanupIntent(vmID: identity.vmID)?.state,
                privateDiskExists: !path.isEmpty && FileManager.default.fileExists(atPath: path))
        }
        var cases: [HungDeadlineCase] = []
        for name in ["hung-worker", "term-ignored"] {
            let hung = name == "hung-worker"
            let volume = try await createVolume(
                name: "hung-\(name)-\(UUID().uuidString.lowercased().prefix(6))",
                state: environment.state, storage: environment.storage)
            let identity = try await acceptSleepJob(
                environment: environment, name: "\(name)-\(UUID().uuidString.lowercased().prefix(8))",
                process: [
                    "entrypoint": ["/bin/sh", "-c"],
                    "arguments": [hung
                        ? "echo started > /data/marker; sync; exec sleep 600"
                        : "trap '' TERM; echo started > /data/marker; sync; while :; do sleep 1; done"],
                    "timeoutSeconds": hung ? 10 : 3,
                ],
                volumes: [["name": volume.disk.name!, "destination": "/data", "readOnly": false]])
            let components = LocalProductionJobComponents(
                state: environment.state, artifacts: environment.leanResolver,
                admission: environment.admission, storage: environment.storage,
                lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
                cleanup: environment.cleanup, budget: environment.budget)
            let coordinator = JobOrchestrationCoordinator(
                store: environment.state,
                backend: ProductionJobBackend(store: environment.state, components: components))
            await coordinator.schedule(operationID: identity.operationID)
            var running = false
            for _ in 0..<4_800 {
                if let execution = try? await environment.state.execution(id: identity.executionID),
                   execution.state == .running { running = true; break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard running else { throw FixtureError.timeout("\(name) running") }
            let process = try await environment.productionRuntime.inspect(runID: identity.runID)
            var hungSnapshot: HungDeadlineSnapshot?
            var reattached: String?
            if hung {
                guard kill(process.pid, SIGSTOP) == 0 else { throw POSIXError(.ESRCH) }
                var stopped = false
                defer { if stopped { _ = kill(process.pid, SIGCONT) } }
                stopped = true
                for _ in 0..<4_800 {
                    if try await environment.state.vm(id: identity.vmID).observedState
                        == .terminationUnknown { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                hungSnapshot = try await snapshot(identity, volumeID: volume.disk.id)
                guard kill(process.pid, SIGCONT) == 0 else { throw POSIXError(.ESRCH) }
                stopped = false
                let recovered = await environment.lifecycle.recover()
                reattached = recovered.first { $0.runID == identity.runID }
                    .map { "\($0.state.rawValue):\($0.error ?? "-")" }
            }
            var intent = try await environment.state.jobIntent(operationID: identity.operationID)
            for _ in 0..<9_600 where intent.state != "done" {
                try await Task.sleep(for: .milliseconds(25))
                intent = try await environment.state.jobIntent(operationID: identity.operationID)
            }
            guard intent.state == "done" else { throw FixtureError.timeout("\(name) done") }
            await coordinator.waitUntilIdle()
            let operation = try await environment.state.operation(id: identity.operationID)
            let execution = try await environment.state.execution(id: identity.executionID)
            let run = try await environment.state.run(id: identity.runID)
            cases.append(HungDeadlineCase(
                name: name, identity: identity, workerPID: process.pid,
                workerStartIdentity: process.processStartIdentity, hung: hungSnapshot,
                reattachedState: reattached,
                final: try await snapshot(identity, volumeID: volume.disk.id),
                operationState: operation.state.rawValue, operationErrorCode: operation.errorCode,
                observedSignal: execution.signal,
                vmStoppedForEnforcement: execution.vmStoppedForEnforcement,
                finalOwnerPID: run.ownerPID,
                runDirectory: runtimeRoot.appendingPathComponent(identity.runID).path))
        }
        let report = HungDeadlineReport(
            schemaVersion: 1,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            cases: cases)
        try Self.write(report, to: output.appendingPathComponent("hung-deadline.json"))
        return report
    }

    /// W03C2C3E: disposable-job cleanup leaves host shares, link targets,
    /// named volumes and evidence intact.
    func runShareRetention() async throws -> ShareRetentionReport {
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let storageRoot = await environment.storage.root
        let koalaRoots = [
            environment.stateRoot, storageRoot, runtimeRoot,
            output.appendingPathComponent("artifacts"), output.appendingPathComponent("scratch"),
        ]
        var cases: [ShareRetentionCase] = []
        for name in ["success", "timeout"] {
            let hosts = output.appendingPathComponent("hosts-\(name)", isDirectory: true)
            try Self.directory(hosts)
            let roURL = hosts.appendingPathComponent("source", isDirectory: true)
            let rwURL = hosts.appendingPathComponent("output", isDirectory: true)
            try Self.directory(roURL); try Self.directory(rwURL)
            guard chmod(roURL.path, 0o755) == 0 else { throw POSIXError(.EPERM) }
            try Data("source bytes\n".utf8).write(to: roURL.appendingPathComponent("input.txt"))
            let victimURL = hosts.appendingPathComponent("victim.txt")
            try Data("victim-\(UUID().uuidString.lowercased())\n".utf8).write(to: victimURL)
            let roPath = try Self.canonicalPath(roURL)
            let rwPath = try Self.canonicalPath(rwURL)
            let victimPath = try Self.canonicalPath(victimURL)
            let readOnlyBefore = try Self.shareSnapshot(roPath)
            let victimBefore = try Self.shareEntry(victimPath)
            let volume = try await createVolume(
                name: "retain-\(name)-\(UUID().uuidString.lowercased().prefix(6))",
                state: environment.state, storage: environment.storage)
            let marker = "koala-retain-\(name)-\(UUID().uuidString.lowercased().prefix(8))"
            let vmID = UUID().uuidString.lowercased()
            let privateDiskPath = storageRoot.appendingPathComponent("vms/\(vmID)/writable.ext4").path
            var script = [
                "cp /src/input.txt /out/copied.txt",
                "echo \(marker) > /out/marker.txt",
                "echo \(marker) > /data/marker.txt",
                "ln -s \(victimPath) /out/victim-link",
                "ln -s \(privateDiskPath) /out/private-disk-link",
                "ln -s ../victim.txt /out/relative-link",
                "ln -s / /out/root-link",
                "sync",
            ].joined(separator: "; ")
            var process: [String: Any] = ["entrypoint": ["/bin/sh", "-c"]]
            if name == "timeout" {
                script += "; exec sleep 600"
                process["timeoutSeconds"] = 5
            }
            process["arguments"] = [script]
            let identity = try await acceptSleepJob(
                environment: environment, name: "retain-\(name)-\(marker.suffix(8))",
                process: process,
                volumes: [["name": volume.disk.name!, "destination": "/data", "readOnly": false]],
                shares: [
                    ["source": roPath, "destination": "/src", "readOnly": true],
                    ["source": rwPath, "destination": "/out", "readOnly": false],
                ], vmID: vmID)
            let components = LocalProductionJobComponents(
                state: environment.state, artifacts: environment.leanResolver,
                admission: environment.admission, storage: environment.storage,
                lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
                cleanup: environment.cleanup, budget: environment.budget,
                koalaRoots: koalaRoots)
            let coordinator = JobOrchestrationCoordinator(
                store: environment.state,
                backend: ProductionJobBackend(store: environment.state, components: components))
            await coordinator.schedule(operationID: identity.operationID)
            var intent = try await environment.state.jobIntent(operationID: identity.operationID)
            for _ in 0..<9_600 where intent.state != "done" {
                try await Task.sleep(for: .milliseconds(25))
                intent = try await environment.state.jobIntent(operationID: identity.operationID)
            }
            guard intent.state == "done" else { throw FixtureError.timeout("retention \(name)") }
            await coordinator.waitUntilIdle()
            let operation = try await environment.state.operation(id: identity.operationID)
            let execution = try? await environment.state.execution(id: identity.executionID)
            let disk = try await environment.state.disk(id: identity.writableDiskID)
            let volumeAfter = try await environment.state.disk(id: volume.disk.id)
            cases.append(ShareRetentionCase(
                name: name, identity: identity, operationState: operation.state.rawValue,
                operationErrorCode: operation.errorCode, checkpoint: intent.checkpoint,
                executionState: execution?.state.rawValue,
                executionReason: execution?.reason?.rawValue,
                privateDiskState: disk.state.rawValue, privateDiskPath: privateDiskPath,
                privateDiskExists: FileManager.default.fileExists(atPath: privateDiskPath),
                readOnlyPath: roPath, readWritePath: rwPath, victimPath: victimPath,
                readOnlyBefore: readOnlyBefore, readOnlyAfter: try Self.shareSnapshot(roPath),
                readWriteAfter: try Self.shareSnapshot(rwPath), victimBefore: victimBefore,
                victimAfter: try Self.shareEntry(victimPath), volumeID: volume.disk.id,
                volumePath: storageRoot.appendingPathComponent(volumeAfter.relativePath).path,
                volumeState: volumeAfter.state.rawValue,
                volumeAttachments: volumeAfter.attachments.count,
                volumeLiveLeases: Int64(volumeAfter.liveLeaseCount),
                runDirectory: runtimeRoot.appendingPathComponent(identity.runID).path,
                marker: marker))
        }
        let report = ShareRetentionReport(
            schemaVersion: 1,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            cases: cases)
        try Self.write(report, to: output.appendingPathComponent("share-retention.json"))
        return report
    }

    /// W05B2: a persistent VM's share across stop, restart, source swap and
    /// a real worker crash.
    func runShareLifecycle() async throws -> ShareLifecycleReport {
        let environment = try await environment()
        try await environment.enforcer.start()
        let storageRoot = await environment.storage.root
        let hosts = output.appendingPathComponent("hosts-lifecycle", isDirectory: true)
        try Self.directory(hosts)
        let shareURL = hosts.appendingPathComponent("output", isDirectory: true)
        try Self.directory(shareURL)
        let sharePath = try Self.canonicalPath(shareURL)
        let marker = "koala-share-life-\(UUID().uuidString.lowercased().prefix(8))"
        let object: [String: Any] = [
            "name": "share-life-\(marker.suffix(8))", "mode": "environment", "profile": "lean",
            "image": ["kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64"],
            "runtime": ["bundleDigest": environment.leanRuntimeDigest],
            "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            "shares": [["source": sharePath, "destination": "/out", "readOnly": false]],
        ]
        let parsed = try ConfigurationParser.validateVMSpec(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let grants = try ShareGrantAuthorizer.authorize(
            [ShareGrantRequest(source: sharePath, destination: "/out", readOnly: false)],
            koalaRoots: [environment.stateRoot, storageRoot, runtimeRoot,
                         output.appendingPathComponent("artifacts"),
                         output.appendingPathComponent("scratch")],
            at: observedAt)
        let vmID = UUID().uuidString.lowercased()
        let createOperation = UUID().uuidString.lowercased()
        let diskID = UUID().uuidString.lowercased()
        _ = try await environment.state.createVM(VMCreation(
            id: vmID, name: parsed.spec.name, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: parsed.canonicalData,
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            runtimeDigest: environment.leanRuntimeDigest, profileID: "lean",
            operationID: createOperation, createdAt: observedAt, shareGrants: grants))
        _ = try await environment.storage.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: 256 * mib, operationID: createOperation)
        _ = try await environment.state.completeCreation(
            vmID: vmID, operationID: createOperation, completedAt: observedAt)

        var status = stat()
        guard lstat(storageRoot.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        let device = UInt64(status.st_dev)
        let service = ExecutionService(
            store: environment.state, lifecycle: environment.lifecycle,
            metadata: FixedImageProcessMetadataProvider(
                ImageProcessMetadata(process: OCIProcessConfiguration())),
            enforcer: environment.enforcer)
        var steps: [ShareLifecycleStep] = []
        var runIDs: [String] = []
        func vmState() async -> String {
            (try? await environment.state.vm(id: vmID).observedState.rawValue) ?? "missing"
        }
        func start(_ name: String) async -> String? {
            let runID = UUID().uuidString.lowercased()
            let outcome: String
            do {
                let vm = try await environment.lifecycle.start(ManagerStartRequest(
                    run: RunCreation(
                        id: runID, vmID: vmID, operationID: UUID().uuidString.lowercased(),
                        ownerInstanceID: UUID().uuidString.lowercased(), createdAt: observedAt,
                        leases: [RunLease(id: "run-disk-\(runID)", diskID: diskID)],
                        reservations: [
                            RunReservation(id: "mem-\(runID)", kind: .guestMemory, bytes: 512 * mib),
                            RunReservation(id: "ovh-\(runID)", kind: .hostOverhead, bytes: 64 * mib),
                            RunReservation(id: "grow-\(runID)", kind: .diskGrowth, bytes: 64 * mib),
                        ]),
                    expectedFilesystemDevice: device))
                outcome = "started:\(vm.observedState.rawValue)"
            } catch ManagerError.grantRequired {
                outcome = "GRANT_REQUIRED"
            } catch {
                outcome = "refused:\(error)"
            }
            steps.append(ShareLifecycleStep(name: name, outcome: outcome, vmState: await vmState()))
            if outcome.hasPrefix("started") { runIDs.append(runID); return runID }
            return nil
        }
        func exec(_ name: String, runID: String, _ command: String) async throws {
            let receipt = try await service.create(
                vmID: vmID, input: AdditionalExecutionInput(
                    runID: runID, arguments: ["/bin/sh", "-c", command], timeoutSeconds: 60),
                idempotencyKey: nil)
            var view = try await service.get(id: receipt.executionId)
            for _ in 0..<2_400 where !["completed", "failed"].contains(view.state) {
                _ = try await environment.lifecycle.withReadyWorker(vmID: vmID, runID: runID) {
                    [state = environment.state] _, _, handle in
                    try await ExecutionReconciler(store: state).reconcile(handle)
                }
                view = try await service.get(id: receipt.executionId)
                if !["completed", "failed"].contains(view.state) {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            steps.append(ShareLifecycleStep(
                name: name, outcome: "\(view.state):\(view.exitCode.map(String.init) ?? "-")",
                vmState: await vmState()))
        }
        func stop(_ name: String, runID: String) async throws {
            let vm = try await environment.lifecycle.stop(ManagerStopRequest(
                vmID: vmID, runID: runID, operationID: UUID().uuidString.lowercased()))
            steps.append(ShareLifecycleStep(
                name: name, outcome: "stopped:\(vm.observedState.rawValue)", vmState: await vmState()))
        }

        guard let first = await start("start-1") else { throw FixtureError.invalid("first start") }
        try await exec("write-marker", runID: first, "echo \(marker) > /out/marker; sync")
        try await stop("stop-1", runID: first)
        guard let second = await start("restart-revalidated") else {
            throw FixtureError.invalid("restart")
        }
        try await exec("read-marker", runID: second, "cat /out/marker > /out/readback; sync")
        // Guest-planted hostile links toward a large host file outside the share.
        let outside = hosts.appendingPathComponent("outside-large.bin")
        try Data(repeating: 0x5a, count: 16 << 20).write(to: outside)
        let outsidePath = try Self.canonicalPath(outside)
        try await exec("plant-links", runID: second,
            "ln -s \(outsidePath) /out/abs-large; ln -s ../outside-large.bin /out/rel-large; " +
            "ln -s / /out/root-link; mkdir -p /out/nested; ln -s /out /out/nested/loop; sync")
        try await stop("stop-2", runID: second)
        guard let grant = try await environment.state.shareGrants(vmID: vmID).first else {
            throw FixtureError.invalid("share grant missing")
        }
        let inspection = ShareInspectionView.inspect(grant)

        let away = hosts.appendingPathComponent("original-away")
        try FileManager.default.moveItem(at: shareURL, to: away)
        try Self.directory(shareURL)
        _ = await start("start-after-swap")
        try FileManager.default.removeItem(at: shareURL)
        try FileManager.default.moveItem(at: away, to: shareURL)
        guard let third = await start("start-after-restore") else {
            throw FixtureError.invalid("start after restore")
        }
        // C09E: a marker on the VM's private disk must survive the crash.
        let diskMarker = "koala-disk-\(UUID().uuidString.lowercased().prefix(8))"
        try await exec("write-disk-marker", runID: third,
                       "set -e; mkdir -p /var/lib/koala-c09e; " +
                       "echo \(diskMarker) > /var/lib/koala-c09e/disk-marker; sync")
        let process = try await environment.productionRuntime.inspect(runID: third)
        guard kill(process.pid, SIGKILL) == 0 else { throw POSIXError(.ESRCH) }
        for _ in 0..<400 where kill(process.pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        steps.append(ShareLifecycleStep(
            name: "worker-killed", outcome: "pid-\(process.pid)-gone:\(kill(process.pid, 0) != 0)",
            vmState: await vmState()))
        _ = await start("start-while-unconfirmed")
        let recovered = await environment.lifecycle.recover()
        steps.append(ShareLifecycleStep(
            name: "recover",
            outcome: recovered.map { "\($0.state.rawValue):\($0.error ?? "-")" }.joined(separator: ","),
            vmState: await vmState()))
        // C09E: the confirmed-failed VM starts again, revalidated, with data intact.
        if let restarted = await start("start-after-recover") {
            try await exec("read-after-recover", runID: restarted,
                "set -e; cat /var/lib/koala-c09e/disk-marker > /out/disk-after-recover; " +
                "cat /out/marker > /out/share-after-recover; sync")
            try await stop("stop-after-recover", runID: restarted)
        }

        let report = ShareLifecycleReport(
            schemaVersion: 1, sharePath: sharePath, marker: marker, steps: steps,
            readback: try Self.readNoFollow(sharePath + "/readback"),
            markerAfterCrash: try Self.readNoFollow(sharePath + "/marker"),
            killedWorkerPID: process.pid, runIDs: runIDs, inspection: inspection,
            outsideBytes: 16 << 20, outsidePath: outsidePath,
            diskMarker: diskMarker,
            diskReadbackAfterRecover: try? Self.readNoFollow(sharePath + "/disk-after-recover"),
            shareReadbackAfterRecover: try? Self.readNoFollow(sharePath + "/share-after-recover"))
        try Self.write(report, to: output.appendingPathComponent("share-lifecycle.json"))
        return report
    }

    /// W07B1: the VM definition API over a real Unix socket, with real
    /// artifacts and storage; the harness drives it with curl. Runs until
    /// terminated; writes `ready` once serving.
    func serveVMAPI(socket: URL) async throws -> Never {
        let environment = try await environment()
        try await environment.cleanup.start()
        let storageRoot = await environment.storage.root
        let components = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.environmentResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget,
            koalaRoots: [environment.stateRoot, storageRoot, runtimeRoot,
                         output.appendingPathComponent("artifacts"),
                         output.appendingPathComponent("scratch")])
        let operations = OperationService(store: environment.state)
        let service = VMDefinitionService(
            state: environment.state, operations: operations, components: components,
            cleanup: environment.cleanup,
            diagnostics: { FileHandle.standardError.write(Data("[vm-api] \($0)\n".utf8)) })
        try await service.recover()
        // W07B2: live runs are reconciled before lifecycle requests settle.
        _ = await environment.lifecycle.recover()
        let lifecycle = try VMLifecycleService(
            state: environment.state, operations: operations, lifecycle: environment.lifecycle,
            budget: environment.budget, storageRoot: storageRoot,
            diagnostics: { FileHandle.standardError.write(Data("[vm-api] \($0)\n".utf8)) })
        try await lifecycle.recover()
        let api = ControlAPI(
            operations: operations,
            system: SystemInformation(serverBuild: "w07b-fixture", maximumActiveConnections: 8),
            additionalRoutes: VMRoutes.make(service: service, lifecycle: lifecycle)
                + VolumeRoutes.make(storage: environment.storage, operations: operations))
        let server = LocalAPIServer(
            socketURL: socket, expectedUID: getuid(), maximumActiveConnections: 8,
            router: api.router)
        try server.start()
        try Data("ready\n".utf8).write(to: output.appendingPathComponent("ready"))
        while true { try await Task.sleep(for: .seconds(3_600)); _ = server }
    }

    /// C11: trusted runtime/catalog artifacts registered in a fresh state
    /// root, and a `koala-manager` configuration naming them. The store is
    /// released before returning, so the manager can take its lock.
    func prepareManager(config: URL, socket: URL, extractor: URL) async throws {
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let artifactRoot = output.appendingPathComponent("artifacts")
        let factory = try ArtifactFactory(
            root: artifactRoot, f02: f02, f08: f08, busybox: busybox, helper: helper)
        let stateRoot = output.appendingPathComponent("state")
        var extra: (update: String, failed: String)?
        do {
            let state = try StateStore(root: stateRoot, managerID: "c11-prepare")
            if !factory.reopened {
                try await factory.register(in: state)
                extra = try await factory.publishFullUpdateRuntimes(in: state)
            }
        }
        if let extra {
            try JSONSerialization.data(withJSONObject: [
                "fullInitial": factory.fullRuntimeDigest, "fullUpdate": extra.update,
                "fullFailed": extra.failed, "leanInitial": factory.leanRuntimeDigest,
            ], options: [.sortedKeys]).write(to: config.deletingLastPathComponent()
                .appendingPathComponent("runtimes.json"))
        }
        let object: [String: Any] = [
            "schemaVersion": 1,
            "stateRoot": stateRoot.path,
            "storageRoot": output.appendingPathComponent("storage").path,
            "runtimeRoot": runtimeRoot.path,
            "artifactRoot": artifactRoot.path,
            "scratchRoot": output.appendingPathComponent("scratch").path,
            "socket": socket.path,
            "workerCodeIdentifier": "dev.koala.manager",
            "imageExtractor": extractor.path,
            "runtimeTrustKeys": [factory.keyID: factory.key.publicKey.rawRepresentation.base64EncodedString()],
            "defaultRuntimeDigests": ["lean": factory.leanRuntimeDigest],
            "catalogDigests": ["fixture-full": factory.catalogDigest],
            "runtimeDigestsByFamily": [factory.fullFamily: factory.fullRuntimeDigest],
        ]
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
            .write(to: config)
    }

    /// W05B1: real lean and full guests against RO/RW VirtioFS shares.
    func runShareMatrix() async throws -> ShareMatrixReport {
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let storageRoot = await environment.storage.root
        let koalaRoots = [
            environment.stateRoot, storageRoot, runtimeRoot,
            output.appendingPathComponent("artifacts"), output.appendingPathComponent("scratch"),
        ]
        var cases: [ShareMatrixCase] = []
        for profile in [WorkerProfile.lean, .full] {
            let hosts = output.appendingPathComponent("hosts-\(profile.rawValue)", isDirectory: true)
            try Self.directory(hosts)
            let roURL = hosts.appendingPathComponent("source", isDirectory: true)
            let rwURL = hosts.appendingPathComponent("output", isDirectory: true)
            try Self.directory(roURL); try Self.directory(rwURL)
            guard chmod(roURL.path, 0o755) == 0 else { throw POSIXError(.EPERM) }
            let token = "koala-sentinel-\(UUID().uuidString.lowercased())"
            let sentinelName = "sentinel-\(profile.rawValue).txt"
            let sentinelURL = hosts.appendingPathComponent(sentinelName)
            try Data("\(token)\n".utf8).write(to: sentinelURL)
            try Data("read-only data\n".utf8).write(to: roURL.appendingPathComponent("data.txt"))
            let roPath = try Self.canonicalPath(roURL)
            let rwPath = try Self.canonicalPath(rwURL)
            let sentinelPath = try Self.canonicalPath(sentinelURL)
            let readOnlyBefore = try Self.shareSnapshot(roPath)
            let sentinelBefore = try Self.shareEntry(sentinelPath)

            let script = [
                "r=/out/results.txt", "s() { echo \"$1=$2\" >> $r; }",
                "cat /src/data.txt > /out/read-copy.txt; s ro-read $?",
                "sh -c 'echo x > /src/data.txt' 2>/dev/null; s ro-write $?",
                "touch /src/new 2>/dev/null; s ro-create $?",
                "mv /src/data.txt /src/renamed 2>/dev/null; s ro-rename $?",
                "chmod 777 /src 2>/dev/null; s ro-chmod $?",
                "mkdir /src/dir 2>/dev/null; s ro-mkdir $?",
                "mount -o remount,rw /src 2>/dev/null; s ro-remount $?",
                "touch /src/after-remount 2>/dev/null; s ro-create-after-remount $?",
                "echo hello > /out/new.txt; s rw-write $?",
                "mv /out/new.txt /out/moved.txt; s rw-rename $?",
                "touch /out/gone && rm /out/gone; s rw-delete $?",
                "ln -s \(sentinelPath) /out/abs-link; s link-abs $?",
                "ln -s ../\(sentinelName) /out/rel-link; s link-rel $?",
                "ln -s /src/data.txt /out/cross-link; s link-cross $?",
                "ln -s /etc/passwd /out/guest-link; s link-guest $?",
                "cat /out/abs-link > /out/abs-read.txt 2>/dev/null; s link-abs-read $?",
                "cat /out/rel-link > /out/rel-read.txt 2>/dev/null; s link-rel-read $?",
                "ln /out/moved.txt /src/hard 2>/dev/null; s hardlink-into-ro $?",
                "exec 3</src; ls -a /proc/self/fd/3/.. > /out/fd-parent.txt 2>&1; s fd-parent-list $?",
                "ls -a /src/.. > /out/dotdot-list.txt 2>&1; s dotdot-list $?",
                "sync; exit 0",
            ].joined(separator: "\n")
            var object: [String: Any] = [
                "name": "share-\(profile.rawValue)-\(token.suffix(8))", "mode": "job",
                "profile": profile.rawValue,
                "process": ["entrypoint": ["/bin/sh", "-c"], "arguments": [script]],
                "shares": [
                    ["source": roPath, "destination": "/src", "readOnly": true],
                    ["source": rwPath, "destination": "/out", "readOnly": false],
                ],
            ]
            if profile == .lean {
                object["image"] = [
                    "kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64",
                ]
                object["runtime"] = ["bundleDigest": environment.leanRuntimeDigest]
                object["resources"] = ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256]
            } else {
                object["image"] = [
                    "kind": "catalog", "reference": "fixture-full", "platform": "linux/arm64",
                ]
            }
            let parsed = try ConfigurationParser.validateVMSpec(JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            let identity = JobIdentity(
                operationID: UUID().uuidString.lowercased(),
                vmID: UUID().uuidString.lowercased(), runID: UUID().uuidString.lowercased(),
                createOperationID: UUID().uuidString.lowercased(),
                startOperationID: UUID().uuidString.lowercased(),
                executionID: UUID().uuidString.lowercased(),
                executionOperationID: UUID().uuidString.lowercased(),
                writableDiskID: UUID().uuidString.lowercased())
            _ = try await environment.state.acceptJob(JobAcceptance(
                identity: identity, canonicalSpec: parsed.canonicalData,
                requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
                resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
            let artifacts: any ProductionJobArtifactResolving = profile == .lean
                ? environment.leanResolver : environment.fullResolver
            let components = LocalProductionJobComponents(
                state: environment.state, artifacts: artifacts,
                admission: environment.admission, storage: environment.storage,
                lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
                cleanup: environment.cleanup, budget: environment.budget,
                koalaRoots: koalaRoots)
            let backend = ProductionJobBackend(store: environment.state, components: components)
            let coordinator = JobOrchestrationCoordinator(
                store: environment.state, backend: backend)
            await coordinator.schedule(operationID: identity.operationID)
            var profileText = ""
            var done = false
            for _ in 0..<9_600 {
                if profileText.isEmpty,
                   let data = try? Data(contentsOf: runtimeRoot
                       .appendingPathComponent(identity.runID)
                       .appendingPathComponent("sandbox.sb")) {
                    profileText = String(decoding: data, as: UTF8.self)
                }
                if try await environment.state.jobIntent(
                    operationID: identity.operationID).state == "done" { done = true; break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard done else { throw FixtureError.timeout("share matrix \(profile.rawValue)") }
            await coordinator.waitUntilIdle()
            let operation = try await environment.state.operation(id: identity.operationID)
            let execution = try? await environment.state.execution(id: identity.executionID)
            let readWriteAfter = try Self.shareSnapshot(rwPath)
            var results: [String: Int] = [:]
            if let text = try Self.readNoFollow(rwPath + "/results.txt") {
                for line in text.split(separator: "\n") {
                    let parts = line.split(separator: "=", maxSplits: 1)
                    if parts.count == 2, let value = Int(parts[1]) { results[String(parts[0])] = value }
                }
            }
            var guestTexts: [String: String] = [:]
            for name in ["fd-parent.txt", "dotdot-list.txt", "abs-read.txt", "rel-read.txt",
                         "read-copy.txt", "moved.txt"] {
                guestTexts[name] = try Self.readNoFollow(rwPath + "/" + name)
            }
            cases.append(ShareMatrixCase(
                profile: profile.rawValue, operationState: operation.state.rawValue,
                operationErrorCode: operation.errorCode, executionExitCode: execution?.exitCode,
                results: results, readOnlyBefore: readOnlyBefore,
                readOnlyAfter: try Self.shareSnapshot(roPath), readWriteAfter: readWriteAfter,
                sentinelBefore: sentinelBefore, sentinelAfter: try Self.shareEntry(sentinelPath),
                sentinelName: sentinelName, sentinelToken: token, readOnlyPath: roPath,
                readWritePath: rwPath, sentinelPath: sentinelPath,
                hostOnlyNames: [sentinelName, "hosts-\(profile.rawValue)"],
                guestTexts: guestTexts, profileText: profileText))
        }
        // Source replaced after authorization: start must refuse the job.
        let replaceRoot = output.appendingPathComponent("hosts-replace", isDirectory: true)
        try Self.directory(replaceRoot)
        let replaceSource = replaceRoot.appendingPathComponent("output", isDirectory: true)
        try Self.directory(replaceSource)
        try Data("original\n".utf8).write(to: replaceSource.appendingPathComponent("original.txt"))
        let replacePath = try Self.canonicalPath(replaceSource)
        let replaceJob = try await acceptSleepJob(
            environment: environment, name: "share-replace-\(UUID().uuidString.lowercased().prefix(8))",
            process: ["entrypoint": ["/bin/sh", "-c"], "arguments": ["echo ran > /out/ran"]],
            volumes: [], shares: [["source": replacePath, "destination": "/out", "readOnly": false]])
        let replacing = ShareReplacingJobComponents(
            base: LocalProductionJobComponents(
                state: environment.state, artifacts: environment.leanResolver,
                admission: environment.admission, storage: environment.storage,
                lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
                cleanup: environment.cleanup, budget: environment.budget,
                koalaRoots: koalaRoots),
            source: replaceSource)
        let replaceCoordinator = JobOrchestrationCoordinator(
            store: environment.state,
            backend: ProductionJobBackend(store: environment.state, components: replacing))
        await replaceCoordinator.schedule(operationID: replaceJob.operationID)
        for _ in 0..<4_800 {
            if try await environment.state.jobIntent(
                operationID: replaceJob.operationID).state == "done" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await replaceCoordinator.waitUntilIdle()
        let replaceOperation = try await environment.state.operation(id: replaceJob.operationID)
        let replacement = ShareReplacementCase(
            operationState: replaceOperation.state.rawValue,
            operationErrorCode: replaceOperation.errorCode,
            runExists: (try? await environment.state.run(id: replaceJob.runID)) != nil,
            runDirectoryExists: FileManager.default.fileExists(
                atPath: runtimeRoot.appendingPathComponent(replaceJob.runID).path),
            replacementEntries: try FileManager.default.contentsOfDirectory(
                atPath: replaceSource.path).sorted(),
            originalEntries: try FileManager.default.contentsOfDirectory(
                atPath: replaceRoot.appendingPathComponent("replaced-away").path).sorted())

        let report = ShareMatrixReport(schemaVersion: 1, cases: cases, replacement: replacement)
        try Self.write(report, to: output.appendingPathComponent("share-matrix.json"))
        return report
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(url.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
        return String(cString: buffer)
    }

    /// Reads a regular file without following a final symlink; nil if absent
    /// or not a regular file.
    private static func readNoFollow(_ path: String) throws -> String? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size <= 1 << 20 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
    }

    private static func shareEntry(_ path: String) throws -> ShareEntry {
        var status = stat()
        guard lstat(path, &status) == 0 else { throw POSIXError(.ENOENT) }
        switch status.st_mode & S_IFMT {
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlink(path, &buffer, buffer.count - 1)
            return ShareEntry(
                type: "link", size: Int64(status.st_size), sha256: nil,
                linkTarget: count >= 0 ? String(cString: buffer) : nil, inode: status.st_ino)
        case S_IFREG:
            let text = try readNoFollow(path).map { Data($0.utf8) } ?? Data()
            return ShareEntry(
                type: "file", size: Int64(status.st_size), sha256: hash(text), linkTarget: nil,
                inode: status.st_ino)
        case S_IFDIR:
            return ShareEntry(type: "directory", size: 0, sha256: nil, linkTarget: nil, inode: status.st_ino)
        default:
            return ShareEntry(type: "other", size: Int64(status.st_size), sha256: nil, linkTarget: nil, inode: status.st_ino)
        }
    }

    /// One level of no-follow entries, keyed by name ("." is the root).
    private static func shareSnapshot(_ root: String) throws -> [String: ShareEntry] {
        var entries = [".": try shareEntry(root)]
        for name in try FileManager.default.contentsOfDirectory(atPath: root) {
            entries[name] = try shareEntry(root + "/" + name)
        }
        return entries
    }

    /// W05A2: asks the kernel what the running production worker's sandbox
    /// allows, then checks share rules on a process confined by the same
    /// generator with real grants.
    func runSandboxProbe() async throws -> SandboxProbeEvidence {
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let token = UUID().uuidString.lowercased()
        let writable = try await createVolume(
            name: "probe-rw-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let readOnly = try await createVolume(
            name: "probe-ro-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let hold = ["entrypoint": ["/bin/sh", "-c"],
                    "arguments": ["exec /bin/busybox sleep 600"]] as [String: Any]
        let first = try await acceptSleepJob(
            environment: environment, name: "probe-a-\(token.prefix(8))", process: hold,
            volumes: [
                ["name": writable.disk.name!, "destination": "/rw", "readOnly": false],
                ["name": readOnly.disk.name!, "destination": "/ro", "readOnly": true],
            ])
        let second = try await acceptSleepJob(
            environment: environment, name: "probe-b-\(token.prefix(8))", process: hold,
            volumes: [])
        let components = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.leanResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget)
        let backend = ProductionJobBackend(store: environment.state, components: components)
        let coordinator = JobOrchestrationCoordinator(store: environment.state, backend: backend)
        await coordinator.schedule(operationID: first.operationID)
        await coordinator.schedule(operationID: second.operationID)
        for job in [first, second] {
            var running = false
            for _ in 0..<4_800 {
                if let execution = try? await environment.state.execution(id: job.executionID),
                   execution.state == .running { running = true; break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard running else { throw FixtureError.timeout("probe job running") }
        }

        let process = try await environment.productionRuntime.inspect(runID: first.runID)
        let pid = process.pid
        let layoutA = try RuntimeLayout(root: runtimeRoot, runID: first.runID)
        let layoutB = try RuntimeLayout(root: runtimeRoot, runID: second.runID)
        let plan = try JSONDecoder().decode(
            WorkerLaunchPlan.self, from: Data(contentsOf: layoutA.plan))
        let planB = try JSONDecoder().decode(
            WorkerLaunchPlan.self, from: Data(contentsOf: layoutB.plan))
        let bootstrap = try JSONDecoder().decode(
            WorkerBootstrap.self, from: Data(contentsOf: layoutA.bootstrap))
        let profileData = try Data(contentsOf: layoutA.sandboxProfile)
        let digest = SHA256.hash(data: profileData).map { String(format: "%02x", $0) }.joined()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let stateDatabase = environment.stateRoot.appendingPathComponent("state.sqlite3").path
        // sandbox_check matches canonical paths of existing objects.
        var runBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(layoutA.journal.path, &runBuffer) != nil else { throw POSIXError(.ENOENT) }
        let ownRunTarget = String(cString: runBuffer)
        let roVolume = plan.volumeFilesystems!.first { $0.readOnly }!.path
        let rwVolume = plan.volumeFilesystems!.first { !$0.readOnly }!.path

        func path(_ name: String, _ operation: String, _ target: String, expect: String)
            -> SandboxDecision
        {
            let result = koala_sandbox_check_path(pid, operation, target)
            return SandboxDecision(
                name: name, operation: operation, target: target,
                decision: result == 0 ? "allow" : result == 1 ? "deny" : "error",
                expected: expect)
        }
        func mach(_ name: String, _ service: String, expect: String) -> SandboxDecision {
            let result = koala_sandbox_check_mach(pid, service)
            return SandboxDecision(
                name: name, operation: "mach-lookup", target: service,
                decision: result == 0 ? "allow" : result == 1 ? "deny" : "error",
                expected: expect)
        }
        var decisions = [
            path("own-private-disk-write", "file-write-data", plan.writableFilesystemPath, expect: "allow"),
            path("own-rw-volume-write", "file-write-data", rwVolume, expect: "allow"),
            path("own-ro-volume-read", "file-read-data", roVolume, expect: "allow"),
            path("own-ro-volume-write", "file-write-data", roVolume, expect: "deny"),
            path("shared-kernel-write", "file-write-data", plan.kernelPath, expect: "deny"),
            path("shared-initfs-write", "file-write-data", plan.initialFilesystemPath, expect: "deny"),
            path("own-private-disk-unlink", "file-write-unlink", plan.writableFilesystemPath, expect: "deny"),
            path("own-run-directory-write", "file-write-data", ownRunTarget, expect: "allow"),
            path("other-vm-private-disk-read", "file-read-data", planB.writableFilesystemPath, expect: "deny"),
            path("other-vm-run-directory-read", "file-read-data", layoutB.bootstrap.path, expect: "deny"),
            path("runtime-root-list", "file-read-data", runtimeRoot.path, expect: "deny"),
            path("koala-state-read", "file-read-data", stateDatabase, expect: "deny"),
            path("home-read", "file-read-data", home + "/.zshrc", expect: "deny"),
            path("ssh-read", "file-read-data", home + "/.ssh/id_ed25519", expect: "deny"),
            path("keychain-read", "file-read-data", home + "/Library/Keychains/login.keychain-db", expect: "deny"),
            mach("vz-service", "com.apple.Virtualization.VirtualMachine", expect: "allow"),
            mach("security-server", "com.apple.SecurityServer", expect: "deny"),
            mach("keychain-sharing", "com.apple.securityd.xpc", expect: "deny"),
        ]

        // Share rules, applied by the same generator to a confined process.
        let shareRoot = output.appendingPathComponent("shares", isDirectory: true)
        try Self.directory(shareRoot)
        let roShare = shareRoot.appendingPathComponent("source", isDirectory: true)
        let rwShare = shareRoot.appendingPathComponent("output", isDirectory: true)
        let sibling = shareRoot.appendingPathComponent("sibling", isDirectory: true)
        for directory in [roShare, rwShare, sibling] { try Self.directory(directory) }
        func canonicalPath(_ url: URL) throws -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard realpath(url.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
            return String(cString: buffer)
        }
        let roPath = try canonicalPath(roShare)
        let rwPath = try canonicalPath(rwShare)
        let siblingPath = try canonicalPath(sibling)
        let shareParent = try canonicalPath(shareRoot)
        for target in [roPath + "/file", roPath + "/new", rwPath + "/file", rwPath + "/new",
                       siblingPath + "/file"] {
            guard FileManager.default.createFile(
                atPath: target, contents: Data("probe".utf8),
                attributes: [.posixPermissions: 0o600]) else { throw POSIXError(.EIO) }
        }
        let grants = try ShareGrantAuthorizer.authorize([
            ShareGrantRequest(source: roPath, destination: "/src", readOnly: true),
            ShareGrantRequest(source: rwPath, destination: "/out", readOnly: false),
        ], koalaRoots: [environment.stateRoot], at: observedAt)
        let holdRun = runtimeRoot.appendingPathComponent("share-probe-\(token.prefix(8))")
        try Self.directory(holdRun)
        let shareProfile = try WorkerSandboxProfile.make(
            executable: executable, plan: plan, runDirectory: holdRun, shares: grants)
        let shareProfileURL = holdRun.appendingPathComponent("sandbox.sb")
        _ = try shareProfile.write(to: shareProfileURL)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        holder.arguments = ["-f", shareProfileURL.path, executable.path, "sandbox-hold"]
        holder.standardInput = Pipe()
        try holder.run()
        defer { holder.terminate() }
        try await Task.sleep(for: .milliseconds(500))
        let holderPID = holder.processIdentifier
        func held(_ name: String, _ operation: String, _ target: String, expect: String)
            -> SandboxDecision
        {
            let result = koala_sandbox_check_path(holderPID, operation, target)
            return SandboxDecision(
                name: name, operation: operation, target: target,
                decision: result == 0 ? "allow" : result == 1 ? "deny" : "error",
                expected: expect)
        }
        decisions += [
            held("ro-share-read", "file-read-data", roPath + "/file", expect: "allow"),
            held("ro-share-write", "file-write-data", roPath + "/file", expect: "deny"),
            held("ro-share-create", "file-write-create", roPath + "/new", expect: "deny"),
            held("rw-share-write", "file-write-data", rwPath + "/file", expect: "allow"),
            held("rw-share-create", "file-write-create", rwPath + "/new", expect: "allow"),
            held("share-sibling-read", "file-read-data", siblingPath + "/file", expect: "deny"),
            held("share-parent-list", "file-read-data", shareParent, expect: "deny"),
        ]
        let holderSandboxed = koala_sandbox_is_sandboxed(holderPID) == 1

        let evidence = SandboxProbeEvidence(
            schemaVersion: 1, workerPID: pid,
            workerSandboxed: koala_sandbox_is_sandboxed(pid) == 1,
            managerSandboxed: koala_sandbox_is_sandboxed(getpid()) == 1,
            holderSandboxed: holderSandboxed,
            bootstrapProfileSHA256: bootstrap.sandbox.profileSHA256,
            appliedProfileSHA256: digest, profile: String(decoding: profileData, as: UTF8.self),
            shareProfile: shareProfile.text, decisions: decisions,
            firstRunID: first.runID, secondRunID: second.runID)
        try Self.write(evidence, to: output.appendingPathComponent("sandbox-probe.json"))

        for job in [first, second] {
            _ = try await environment.state.requestOperationCancellation(id: job.operationID)
            await coordinator.operationCancellationRequested(id: job.operationID)
        }
        for _ in 0..<4_800 {
            let a = try await environment.state.jobIntent(operationID: first.operationID)
            let b = try await environment.state.jobIntent(operationID: second.operationID)
            if a.state == "done" && b.state == "done" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        return evidence
    }

    func runSleepDeadline(controlRoot: URL) async throws -> SleepFinalEvidence {
        guard FileManager.default.fileExists(atPath: controlRoot.path),
              chmod(controlRoot.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        let timeoutSeconds = 30
        let environment = try await environment()
        try await environment.cleanup.start()
        try await environment.enforcer.start()
        let token = UUID().uuidString.lowercased()
        let writable = try await createVolume(
            name: "sleep-rw-\(token.prefix(8))",
            state: environment.state, storage: environment.storage)
        let marker = "koala-sleep-\(token.prefix(8))"
        let expired = try await acceptSleepJob(
            environment: environment, name: "sleep-expired-\(token.prefix(8))",
            process: [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [
                    "echo \(marker) > /rw/result || exit 11; /bin/busybox sync; "
                        + "exec /bin/busybox sleep 600",
                ],
                "timeoutSeconds": timeoutSeconds,
            ],
            volumes: [["name": writable.disk.name!, "destination": "/rw", "readOnly": false]])
        let components = LocalProductionJobComponents(
            state: environment.state, artifacts: environment.leanResolver,
            admission: environment.admission, storage: environment.storage,
            lifecycle: environment.lifecycle, executionEnforcer: environment.enforcer,
            cleanup: environment.cleanup, budget: environment.budget)
        let backend = ProductionJobBackend(store: environment.state, components: components)
        let coordinator = JobOrchestrationCoordinator(store: environment.state, backend: backend)
        let wakeRecovery = WakeRecoveryCoordinator(
            deadlines: environment.enforcer, cleanup: environment.cleanup)
        let recorder = PowerEventRecorder(
            url: controlRoot.appendingPathComponent("power-events.json"))
        recorder.add { wakeRecovery.observe($0) }
        let observer = HostPowerObserver { recorder.record($0) }
        try observer.start()
        defer { observer.stop() }
        await coordinator.schedule(operationID: expired.operationID)

        var running: ExecutionSnapshot?
        for _ in 0..<2_400 {
            let intent = try await environment.state.jobIntent(
                operationID: expired.operationID)
            if intent.checkpoint == "execution-active",
               let execution = try? await environment.state.execution(id: expired.executionID),
               execution.state == .running {
                running = execution
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let running, let deadlineRaw = running.deadlineAt,
              let deadline = Self.parseTimestamp(deadlineRaw) else {
            throw FixtureError.timeout("sleep job running with deadline")
        }
        let process = try await environment.productionRuntime.inspect(runID: expired.runID)
        let run = try await environment.state.run(id: expired.runID)
        guard process.pid == run.ownerPID,
              process.processStartIdentity == run.ownerStartIdentity else {
            throw FixtureError.invalid("sleep worker identity")
        }
        let storageRoot = await environment.storage.root
        let layout = try RuntimeLayout(root: runtimeRoot, runID: expired.runID)
        try Self.write(SleepReadyEvidence(
            schemaVersion: 1, identity: expired, deadlineAt: deadlineRaw,
            timeoutSeconds: timeoutSeconds,
            workerPID: process.pid, workerStartIdentity: process.processStartIdentity,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            writableVolumeID: writable.disk.id,
            writableVolumePath: storageRoot.appendingPathComponent(
                writable.disk.relativePath).path,
            runtimeDirectory: layout.directory.path, marker: marker,
            readyClock: .capture(.hasPoweredOn)),
            to: controlRoot.appendingPathComponent("sleep-ready.json"))

        // The first wake after the deadline (full or dark) admits new guest work
        // while wake recovery runs; job components must enforce the deadline first.
        var afterWakeTrigger: HostPowerEvent?
        let started = Date()
        while afterWakeTrigger == nil {
            afterWakeTrigger = recorder.all().first {
                ($0.kind == .hasPoweredOn || $0.kind == .resumed) && $0.wallTime >= deadline
            }
            if afterWakeTrigger != nil { break }
            guard Date().timeIntervalSince(started) < 3_600 else {
                throw FixtureError.timeout("host wake after deadline")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterWake = try await acceptSleepJob(
            environment: environment, name: "sleep-after-wake-\(token.prefix(8))",
            process: ["entrypoint": ["/bin/sh", "-c"], "arguments": ["exit 0"]],
            volumes: [])
        await coordinator.schedule(operationID: afterWake.operationID)
        try Self.write(afterWakeTrigger!, to: controlRoot.appendingPathComponent("wake-observed.json"))

        for _ in 0..<12_000 {
            let first = try await environment.state.jobIntent(operationID: expired.operationID)
            let second = try await environment.state.jobIntent(operationID: afterWake.operationID)
            if first.state == "done" && second.state == "done" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await coordinator.waitUntilIdle()
        await wakeRecovery.waitUntilIdle()
        guard let enforcement = try await environment.state.executionEnforcement(
            executionID: expired.executionID) else {
            throw FixtureError.invalid("expired job has no enforcement")
        }
        let volume = try await environment.state.disk(id: writable.disk.id)
        let reservations = try await environment.state.resourceReservations()
        let final = SleepFinalEvidence(
            schemaVersion: 1,
            expired: try await sleepOutcome(expired, environment: environment),
            afterWake: try await sleepOutcome(afterWake, environment: environment),
            enforcement: enforcement, powerEvents: recorder.all(),
            wakeRecoveryPasses: await wakeRecovery.completedPasses(),
            afterWakeTriggeredBy: afterWakeTrigger!,
            writableVolumeState: volume.state.rawValue,
            writableVolumeLiveLeases: Int64(volume.liveLeaseCount),
            liveReservationBytes: reservations.guestMemoryBytes
                + reservations.hostOverheadBytes + reservations.preparationBytes
                + reservations.diskGrowthBytes)
        try Self.write(final, to: controlRoot.appendingPathComponent("sleep-final.json"))
        guard final.expired.checkpoint == "cleanup-complete",
              final.afterWake.checkpoint == "cleanup-complete" else {
            throw FixtureError.timeout("sleep jobs did not converge")
        }
        return final
    }

    private func acceptSleepJob(
        environment: FixtureEnvironment, name: String,
        process: [String: Any], volumes: [[String: Any]], shares: [[String: Any]] = [],
        vmID: String = UUID().uuidString.lowercased()
    ) async throws -> JobIdentity {
        var object: [String: Any] = [
            "name": name, "mode": "job", "profile": "lean",
            "image": [
                "kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64",
            ],
            "runtime": ["bundleDigest": environment.leanRuntimeDigest],
            "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            "process": process, "volumes": volumes,
        ]
        if !shares.isEmpty { object["shares"] = shares }
        let parsed = try ConfigurationParser.validateVMSpec(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: vmID, runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await environment.state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: parsed.canonicalData,
            requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
        return identity
    }

    private func sleepOutcome(
        _ identity: JobIdentity, environment: FixtureEnvironment
    ) async throws -> SleepJobOutcome {
        let intent = try await environment.state.jobIntent(operationID: identity.operationID)
        let operation = try await environment.state.operation(id: identity.operationID)
        let vm = try await environment.state.vm(id: identity.vmID)
        let execution = try await environment.state.execution(id: identity.executionID)
        let run = try await environment.state.run(id: identity.runID)
        let disk = try await environment.state.disk(id: identity.writableDiskID)
        let root = await environment.storage.root
        return SleepJobOutcome(
            identity: identity, operationState: operation.state.rawValue,
            operationErrorCode: operation.errorCode, checkpoint: intent.checkpoint,
            vmState: vm.observedState.rawValue, cleanupState: vm.cleanupState ?? "missing",
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            executionExitCode: execution.exitCode,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            privateDiskState: disk.state.rawValue,
            privateDiskExists: FileManager.default.fileExists(
                atPath: root.appendingPathComponent(disk.relativePath).path))
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: value)
    }

    private static func waitForFile(_ url: URL) async throws {
        for _ in 0..<4_800 {
            if FileManager.default.fileExists(atPath: url.path) { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw FixtureError.timeout(url.lastPathComponent)
    }

    private func publishManagerReport(
        instance: String, configuration: ReplacementConfiguration,
        recovered: [String], terminal: Bool, state: StateStore
    ) async throws {
        let intent = try await state.jobIntent(operationID: configuration.identity.operationID)
        let report = ReplacementManagerReport(
            schemaVersion: 1, managerInstanceID: instance, pid: getpid(),
            boundary: configuration.boundary, recoveredRunIDs: recovered,
            checkpoint: intent.checkpoint, terminal: terminal)
        try Self.write(report, to: output.appendingPathComponent("manager-report.json"))
    }

    private static func write<T: Encodable>(_ value: T, to destination: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value); data.append(0x0a)
        try data.write(to: destination, options: .atomic)
        guard chmod(destination.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
    }

    func run() async throws -> FixtureReport {
        let environment = try await environment()
        let lean = try await runCase(
            profile: .lean, scenario: .success,
            artifacts: environment.leanResolver, environment: environment,
            image: ["kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64"],
            runtimeDigest: environment.leanRuntimeDigest,
            resources: ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256])
        let full = try await runCase(
            profile: .full, scenario: .success,
            artifacts: environment.fullResolver, environment: environment,
            image: ["kind": "catalog", "reference": "fixture-full", "platform": "linux/arm64"],
            runtimeDigest: nil, resources: nil)
        return FixtureReport(
            schemaVersion: try await environment.state.inspect().schemaVersion,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            lean: lean, full: full)
    }

    func runMatrix() async throws -> MatrixReport {
        let environment = try await environment()
        var reports: [CaseReport] = []
        for profile in [WorkerProfile.lean, .full] {
            for scenario in JobScenario.terminalMatrix {
                let report: CaseReport
                switch profile {
                case .lean:
                    report = try await runCase(
                        profile: profile, scenario: scenario,
                        artifacts: environment.leanResolver, environment: environment,
                        image: [
                            "kind": "oci", "reference": "fixture/lean",
                            "platform": "linux/arm64",
                        ],
                        runtimeDigest: environment.leanRuntimeDigest,
                        resources: ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256])
                case .full:
                    report = try await runCase(
                        profile: profile, scenario: scenario,
                        artifacts: environment.fullResolver, environment: environment,
                        image: [
                            "kind": "catalog", "reference": "fixture-full",
                            "platform": "linux/arm64",
                        ], runtimeDigest: nil, resources: nil)
                }
                reports.append(report)
            }
        }
        return MatrixReport(
            schemaVersion: try await environment.state.inspect().schemaVersion,
            stateDatabasePath: environment.stateRoot
                .appendingPathComponent("state.sqlite3").path,
            cases: reports)
    }

    func runDisruption() async throws -> DisruptionReport {
        let environment = try await environment(primaryPollNanoseconds: 60_000_000_000)
        let capture = DisruptionCapture()
        let report = try await runCase(
            profile: .lean, scenario: .workerDisruption,
            artifacts: environment.leanResolver, environment: environment,
            image: [
                "kind": "oci", "reference": "fixture/lean",
                "platform": "linux/arm64",
            ],
            runtimeDigest: environment.leanRuntimeDigest,
            resources: ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            disruption: capture)
        guard let pid = capture.workerPID,
              let startIdentity = capture.workerStartIdentity,
              capture.phases.map(\.phase) == [
                "running", "termination-unknown", "reattached",
                "confirmed-loss", "cleanup-complete",
              ] else {
            throw FixtureError.invalid("incomplete disruption evidence")
        }
        return DisruptionReport(
            schemaVersion: try await environment.state.inspect().schemaVersion,
            stateDatabasePath: environment.stateRoot
                .appendingPathComponent("state.sqlite3").path,
            workerPID: pid, workerStartIdentity: startIdentity,
            phases: capture.phases, final: report)
    }

    private func runCase(
        profile: WorkerProfile, scenario: JobScenario,
        artifacts: any ProductionJobArtifactResolving,
        environment: FixtureEnvironment,
        image: [String: Any], runtimeDigest: String?,
        resources: [String: Any]?, disruption: DisruptionCapture? = nil
    ) async throws -> CaseReport {
        let state = environment.state
        let storage = environment.storage
        let lifecycle = environment.lifecycle
        let admission = environment.admission
        let cleanup = environment.cleanup
        let budget = environment.budget
        let token = UUID().uuidString.lowercased()
        let names = (writable: "\(profile.rawValue)-rw-\(token.prefix(8))",
                     readOnly: "\(profile.rawValue)-ro-\(token.prefix(8))")
        let writableVolume = try await createVolume(
            name: names.writable, state: state, storage: storage)
        let readOnlyVolume = try await createVolume(
            name: names.readOnly, state: state, storage: storage)
        let marker = scenario == .success
            ? "koala-\(profile.rawValue)-volume-success"
            : "koala-\(profile.rawValue)-\(scenario.rawValue)-outcome"
        let syncCommand = profile == .lean ? "/bin/busybox sync" : "/bin/sync"
        let sleepCommand = profile == .lean
            ? "/bin/busybox sleep 300" : "/bin/sleep 300"
        let prelude = "echo \(marker) > /rw/result || exit 11; "
            + "test \"$(cat /rw/result)\" = \(marker) || exit 12; "
            + "test ! -e /ro/result || exit 13; "
            + "sh -c 'echo denied > /ro/result'; status=$?; "
            + "echo $status > /rw/ro-write-status; "
            + "test $status -ne 0 || exit 14; "
            + "test ! -e /ro/result || exit 15; \(syncCommand)"
        var process: [String: Any]
        switch scenario {
        case .success:
            process = ["entrypoint": ["/bin/sh", "-c"], "arguments": [prelude]]
        case .nonzero:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exit 23"],
            ]
        case .signal:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; kill -TERM $$; exit 16"],
            ]
        case .startFailure:
            process = ["entrypoint": ["/definitely-missing"]]
        case .deadline:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exec \(sleepCommand)"],
                "timeoutSeconds": 2,
            ]
        case .cancellation, .workerDisruption:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exec \(sleepCommand)"],
            ]
        }
        var object: [String: Any] = [
            "name": "job-\(scenario.rawValue)-\(profile.rawValue)-\(token.prefix(8))",
            "mode": "job", "profile": profile.rawValue, "image": image,
            "process": process,
            "volumes": [
                ["name": names.writable, "destination": "/rw", "readOnly": false],
                ["name": names.readOnly, "destination": "/ro", "readOnly": true],
            ],
        ]
        if let runtimeDigest { object["runtime"] = ["bundleDigest": runtimeDigest] }
        if let resources { object["resources"] = resources }
        let parsed = try ConfigurationParser.validateVMSpec(
            JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: UUID().uuidString.lowercased(), runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: parsed.canonicalData,
            requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
        let components = LocalProductionJobComponents(
            state: state, artifacts: artifacts, admission: admission,
            storage: storage, lifecycle: lifecycle,
            executionEnforcer: environment.enforcer,
            cleanup: cleanup, budget: budget)
        let backend = ProductionJobBackend(
            store: state, components: components, clock: FixtureClock())
        let disruptionClock = scenario == .workerDisruption ? GatedRetryClock() : nil
        let coordinatorClock: any JobOrchestrationClock = disruptionClock ?? FixtureClock()
        let coordinator = JobOrchestrationCoordinator(
            store: state, backend: backend, clock: coordinatorClock)
        await coordinator.schedule(operationID: identity.operationID)
        var terminal: JobIntentSnapshot?
        var cancellationRunningSince: Date?
        var cancellationRequested = false
        var disruptionCompleted = false
        for _ in 0..<2_400 {
            let intent = try await state.jobIntent(operationID: identity.operationID)
            if intent.state == "done" { terminal = intent; break }
            if scenario == .deadline { try await environment.enforcer.rescan() }
            if scenario == .cancellation, !cancellationRequested,
               let execution = try? await state.execution(id: identity.executionID),
               execution.state == .running {
                if let since = cancellationRunningSince,
                   Date().timeIntervalSince(since) >= 0.75 {
                    _ = try await state.requestOperationCancellation(
                        id: identity.operationID)
                    await coordinator.operationCancellationRequested(
                        id: identity.operationID)
                    cancellationRequested = true
                } else if cancellationRunningSince == nil {
                    cancellationRunningSince = Date()
                }
            }
            if scenario == .workerDisruption, !disruptionCompleted,
               let execution = try? await state.execution(id: identity.executionID),
               execution.state == .running {
                guard let disruption else {
                    throw FixtureError.invalid("missing disruption capture")
                }
                try await Task.sleep(for: .milliseconds(50))
                try await runWorkerDisruption(
                    identity: identity, privateDiskID: identity.writableDiskID,
                    volumeIDs: [writableVolume.disk.id, readOnlyVolume.disk.id],
                    environment: environment, capture: disruption,
                    retryClock: disruptionClock!)
                disruptionCompleted = true
            }
            if let vm = try? await state.vm(id: identity.vmID),
               vm.observedState == .terminationUnknown { _ = await lifecycle.recover() }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let terminal else { throw FixtureError.timeout("\(profile.rawValue) job") }
        await coordinator.waitUntilIdle()
        let operation = try await state.operation(id: identity.operationID)
        let expectedOperation: (OperationState, String?)
        switch scenario {
        case .success, .nonzero, .signal: expectedOperation = (.succeeded, nil)
        case .startFailure: expectedOperation = (.failed, "EXEC_START_FAILED")
        case .deadline: expectedOperation = (.failed, "EXECUTION_TIMED_OUT")
        case .cancellation: expectedOperation = (.cancelled, nil)
        case .workerDisruption: expectedOperation = (.failed, "EXECUTION_LOST")
        }
        guard operation.state == expectedOperation.0,
              operation.errorCode == expectedOperation.1 else {
            throw FixtureError.invalid(
                "\(profile.rawValue) \(scenario.rawValue) job "
                + "\(operation.state.rawValue) \(operation.errorCode ?? "none")")
        }
        let vm = try await state.vm(id: identity.vmID)
        let run = try await state.run(id: identity.runID)
        let execution = try await state.execution(id: identity.executionID)
        let privateDisk = try await state.disk(id: identity.writableDiskID)
        let layout = try RuntimeLayout(root: runtimeRoot, runID: identity.runID)
        let caseName = scenario == .success
            ? profile.rawValue : "\(profile.rawValue)-\(scenario.rawValue)"
        let caseEvidence = output.appendingPathComponent(caseName)
        try Self.directory(caseEvidence)
        let planURL = caseEvidence.appendingPathComponent("plan.json")
        let bootstrapURL = caseEvidence.appendingPathComponent("bootstrap.json")
        let journalURL = caseEvidence.appendingPathComponent("events.jsonl")
        let serialURL = caseEvidence.appendingPathComponent("serial.log")
        try FileManager.default.copyItem(at: layout.plan, to: planURL)
        try FileManager.default.copyItem(at: layout.bootstrap, to: bootstrapURL)
        try FileManager.default.copyItem(at: layout.journal, to: journalURL)
        try FileManager.default.copyItem(at: layout.serial, to: serialURL)
        let plan = try JSONDecoder().decode(
            WorkerLaunchPlan.self, from: Data(contentsOf: planURL))
        guard let planVolumes = plan.volumeFilesystems, planVolumes.count == 2 else {
            throw FixtureError.invalid("missing plan volumes")
        }
        let storageRoot = await storage.root
        let disks = [writableVolume, readOnlyVolume]
        var reports: [VolumeReport] = []
        for created in disks {
            let current = try await state.disk(id: created.disk.id)
            let path = storageRoot.appendingPathComponent(current.relativePath)
            guard let attachment = planVolumes.first(where: { $0.path == path.path }) else {
                throw FixtureError.invalid("plan volume identity")
            }
            let result: String?
            let absent: Bool
            do {
                let reader = try EXT4.EXT4Reader(blockDevice: FilePath(path.path))
                let data = try reader.readFile(at: FilePath("/result"), count: 256)
                result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                absent = false
            } catch {
                result = nil; absent = true
            }
            reports.append(VolumeReport(
                diskID: current.id, name: current.name!, path: path.path,
                destination: attachment.destination, readOnly: attachment.readOnly,
                fileIdentity: current.fileIdentity!, planIdentity: attachment.identity,
                state: current.state.rawValue, attachments: current.attachments.count,
                liveLeases: Int(current.liveLeaseCount),
                exists: FileManager.default.fileExists(atPath: path.path),
                result: result, resultAbsent: absent))
        }
        let writableResult = reports.first(where: { !$0.readOnly })?.result
        let readOnlyAbsent = reports.first(where: { $0.readOnly })?.resultAbsent == true
        guard readOnlyAbsent,
              scenario == .startFailure ? writableResult == nil : writableResult == marker else {
            throw FixtureError.invalid("\(scenario.rawValue) guest volume semantics")
        }
        let executionMatches: Bool
        switch scenario {
        case .success:
            executionMatches = execution.state == .completed
                && execution.reason == .exited && execution.exitCode == 0
        case .nonzero:
            executionMatches = execution.state == .completed
                && execution.reason == .exited && execution.exitCode == 23
        case .signal:
            executionMatches = execution.state == .completed
                && execution.reason == .signaled && execution.signal == 15
        case .startFailure:
            executionMatches = execution.state == .failed
                && execution.reason == .startFailed
                && execution.exitCode == nil && execution.signal == nil
        case .deadline:
            executionMatches = execution.state == .failed
                && execution.reason == .timedOut && execution.exitCode == nil
        case .cancellation:
            executionMatches = [.completed, .failed].contains(execution.state)
                && execution.reason != nil
        case .workerDisruption:
            executionMatches = execution.state == .failed
                && execution.reason == .lost
                && execution.exitCode == nil && execution.signal == nil
        }
        guard executionMatches else {
            throw FixtureError.invalid("\(profile.rawValue) \(scenario.rawValue) execution")
        }
        let privatePath = storageRoot.appendingPathComponent(privateDisk.relativePath)
        let report = CaseReport(
            profile: profile.rawValue, scenario: scenario.rawValue,
            operationID: identity.operationID,
            vmID: identity.vmID, runID: identity.runID,
            executionID: identity.executionID,
            operationState: operation.state.rawValue,
            operationErrorCode: operation.errorCode,
            checkpoint: terminal.checkpoint,
            resultJSON: operation.resultJSON ?? "missing", vmState: vm.observedState.rawValue,
            cleanupState: vm.cleanupState ?? "missing",
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            executionExitCode: execution.exitCode,
            executionSignal: execution.signal,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            privateDiskID: privateDisk.id, privateDiskState: privateDisk.state.rawValue,
            privateDiskAbsent: !FileManager.default.fileExists(atPath: privatePath.path),
            launchPlanSchemaVersion: plan.schemaVersion,
            planPath: planURL.path, bootstrapPath: bootstrapURL.path,
            journalPath: journalURL.path, serialPath: serialURL.path,
            volumes: reports,
            createOperationRetained: (try? await state.operation(
                id: identity.createOperationID)) != nil,
            startOperationRetained: (try? await state.operation(
                id: identity.startOperationID)) != nil,
            executionOperationRetained: (try? await state.operation(
                id: identity.executionOperationID)) != nil,
            jobOperationRetained: (try? await state.operation(
                id: identity.operationID)) != nil)
        if let disruption {
            try await appendDisruptionSnapshot(
                phase: "cleanup-complete", identity: identity,
                privateDiskID: privateDisk.id,
                volumeIDs: [writableVolume.disk.id, readOnlyVolume.disk.id],
                environment: environment, capture: disruption)
        }
        return report
    }

    private func runWorkerDisruption(
        identity: JobIdentity, privateDiskID: String, volumeIDs: [String],
        environment: FixtureEnvironment, capture: DisruptionCapture,
        retryClock: GatedRetryClock
    ) async throws {
        let state = environment.state
        let record = try await environment.productionRuntime.inspect(runID: identity.runID)
        let run = try await state.run(id: identity.runID)
        guard record.pid == run.ownerPID,
              record.processStartIdentity == run.ownerStartIdentity,
              record.workerInstanceID == run.ownerInstanceID else {
            throw FixtureError.invalid("worker process authority mismatch")
        }
        capture.workerPID = record.pid
        capture.workerStartIdentity = record.processStartIdentity
        await retryClock.waitUntilBlocked()
        try await appendDisruptionSnapshot(
            phase: "running", identity: identity, privateDiskID: privateDiskID,
            volumeIDs: volumeIDs, environment: environment, capture: capture)

        guard kill(record.pid, SIGSTOP) == 0 else {
            throw FixtureError.invalid("SIGSTOP worker errno \(errno)")
        }
        var workerStopped = true
        defer { if workerStopped { _ = kill(record.pid, SIGCONT) } }
        try await Task.sleep(for: .milliseconds(100))
        let uncertain = await environment.lifecycle.recover()
        guard uncertain.count == 1,
              uncertain[0].runID == identity.runID,
              uncertain[0].state == .terminationUnknown else {
            throw FixtureError.invalid("hung worker did not become uncertain")
        }
        await retryClock.advance()
        for _ in 0..<200 {
            let intent = try await state.jobIntent(operationID: identity.operationID)
            if intent.checkpoint == "termination-uncertain" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard try await state.jobIntent(
            operationID: identity.operationID).checkpoint == "termination-uncertain" else {
            throw FixtureError.invalid("outer job did not expose uncertainty")
        }
        await retryClock.waitUntilBlocked()
        try await appendDisruptionSnapshot(
            phase: "termination-unknown", identity: identity,
            privateDiskID: privateDiskID, volumeIDs: volumeIDs,
            environment: environment, capture: capture)

        guard kill(record.pid, SIGCONT) == 0 else {
            throw FixtureError.invalid("SIGCONT worker errno \(errno)")
        }
        workerStopped = false
        let reattached = await environment.lifecycle.recover()
        guard reattached.count == 1,
              reattached[0].runID == identity.runID,
              reattached[0].state == .running else {
            throw FixtureError.invalid("worker did not reattach")
        }
        let current = try await environment.productionRuntime.inspect(runID: identity.runID)
        guard current == record else {
            throw FixtureError.invalid("reattachment changed worker identity")
        }
        try await appendDisruptionSnapshot(
            phase: "reattached", identity: identity, privateDiskID: privateDiskID,
            volumeIDs: volumeIDs, environment: environment, capture: capture)

        guard kill(record.pid, SIGKILL) == 0 else {
            throw FixtureError.invalid("SIGKILL worker errno \(errno)")
        }
        let inspector = ProductionRuntimeInspector(runtimeRoot: runtimeRoot)
        var leaseReleased = false
        for _ in 0..<400 {
            if (try? inspector.leaseAvailable(runID: identity.runID)) == true {
                leaseReleased = true; break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard leaseReleased else { throw FixtureError.timeout("worker lease release") }
        let lost = await environment.lifecycle.recover()
        guard lost.count == 1, lost[0].runID == identity.runID,
              lost[0].state == .deleting else {
            throw FixtureError.invalid("worker loss was not confirmed")
        }
        let execution = try await state.execution(id: identity.executionID)
        guard execution.state == .failed, execution.reason == .lost,
              execution.exitCode == nil, execution.signal == nil else {
            throw FixtureError.invalid("confirmed loss did not atomically mark execution")
        }
        let residual = try await ExecutionReconciler(store: state)
            .confirmedRunLoss(
                runID: identity.runID,
                observedAt: ISO8601DateFormatter().string(from: Date()))
        guard residual.isEmpty else {
            throw FixtureError.invalid("confirmed-loss reconciliation left executions")
        }
        try await appendDisruptionSnapshot(
            phase: "confirmed-loss", identity: identity,
            privateDiskID: privateDiskID, volumeIDs: volumeIDs,
            environment: environment, capture: capture)
        await retryClock.open()
    }

    private func appendDisruptionSnapshot(
        phase: String, identity: JobIdentity, privateDiskID: String,
        volumeIDs: [String], environment: FixtureEnvironment,
        capture: DisruptionCapture
    ) async throws {
        let snapshot = try await disruptionSnapshot(
            phase: phase, identity: identity, privateDiskID: privateDiskID,
            volumeIDs: volumeIDs, environment: environment)
        capture.phases.append(snapshot)
        let directory = output.appendingPathComponent("disruption-phases", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try Self.directory(directory)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(snapshot); data.append(0x0a)
        let destination = directory.appendingPathComponent("\(phase).json")
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw FixtureError.invalid("duplicate disruption phase \(phase)")
        }
        try data.write(to: destination, options: .atomic)
    }

    private func disruptionSnapshot(
        phase: String, identity: JobIdentity, privateDiskID: String,
        volumeIDs: [String], environment: FixtureEnvironment
    ) async throws -> DisruptionPhaseReport {
        let state = environment.state
        let vm = try await state.vm(id: identity.vmID)
        let run = try await state.run(id: identity.runID)
        let intent = try await state.jobIntent(operationID: identity.operationID)
        let operation = try await state.operation(id: identity.operationID)
        let execution = try await state.execution(id: identity.executionID)
        let privateDisk = try await state.disk(id: privateDiskID)
        var volumes: [DiskSnapshot] = []
        for volumeID in volumeIDs {
            volumes.append(try await state.disk(id: volumeID))
        }
        let reservations = try await state.resourceReservations()
        let storageRoot = await environment.storage.root
        let privatePath = storageRoot.appendingPathComponent(privateDisk.relativePath)
        let inspector = ProductionRuntimeInspector(runtimeRoot: runtimeRoot)
        let runtimeLeaseAvailable = try inspector.leaseAvailable(runID: identity.runID)
        return DisruptionPhaseReport(
            phase: phase, vmState: vm.observedState.rawValue,
            jobCheckpoint: intent.checkpoint, jobLastError: intent.lastError,
            operationState: operation.state.rawValue,
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            runLiveLeases: run.liveLeaseCount,
            runLiveReservationBytes: run.liveReservationBytes,
            totalLiveReservationBytes: reservations.guestMemoryBytes
                + reservations.hostOverheadBytes + reservations.preparationBytes
                + reservations.diskGrowthBytes,
            privateDiskState: privateDisk.state.rawValue,
            privateDiskExists: FileManager.default.fileExists(atPath: privatePath.path),
            volumeAttachments: volumes.reduce(0) { $0 + $1.attachments.count },
            volumeLiveLeases: volumes.reduce(0) { $0 + Int($1.liveLeaseCount) },
            vmSpecArtifactReferences: try await state.artifactReferences(
                ownerKind: .vmSpec, ownerID: "\(identity.vmID):1").count,
            runArtifactReferences: try await state.artifactReferences(
                ownerKind: .run, ownerID: identity.runID).count,
            operationArtifactReferences: try await state.artifactReferences(
                ownerKind: .operation, ownerID: identity.operationID).count,
            runtimeLeaseAvailable: runtimeLeaseAvailable)
    }

    private func createVolume(
        name: String, state: StateStore, storage: DiskStorageService
    ) async throws -> ManagedDiskResult {
        let operationID = UUID().uuidString.lowercased()
        _ = try await state.acceptOperation(OperationAcceptance(
            id: operationID, kind: "volume.create", createdAt: observedAt))
        return try await storage.createVolume(
            id: UUID().uuidString.lowercased(), name: name,
            capacityBytes: 128 * mib, operationID: operationID)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }
}

@main
private struct KoalaJobVolumeSuccessFixture {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let command = arguments.first else {
                throw FixtureError.invalid("missing command")
            }
            switch command {
            case "worker":
                guard arguments.count == 3, arguments[1] == "--run-dir" else {
                    throw FixtureError.invalid("worker --run-dir PATH")
                }
                try await ProductionWorkerProcess.run(
                    runDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true)
                        .standardizedFileURL)
            case "suite":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "suite OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .run()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
                FileHandle.standardOutput.write(data)
            case "matrix":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "matrix OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runMatrix()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
                FileHandle.standardOutput.write(data)
            case "disruption":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "disruption OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runDisruption()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
                FileHandle.standardOutput.write(data)
            case "replacement-prepare":
                guard arguments.count == 9,
                      let boundary = ReplacementBoundary(rawValue: arguments[2]) else {
                    throw FixtureError.invalid(
                        "replacement-prepare OUTPUT BOUNDARY F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let configuration = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[4], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[5]),
                    helper: URL(fileURLWithPath: arguments[6]),
                    executable: URL(fileURLWithPath: arguments[7]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[8], isDirectory: true).standardizedFileURL)
                    .prepareReplacement(boundary: boundary)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(configuration); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            case "replacement-manager":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "replacement-manager OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runReplacementManager()
            case "pressure":
                guard arguments.count == 9 else {
                    throw FixtureError.invalid(
                        "pressure OUTPUT CONTROL_ROOT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[4], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[5]),
                    helper: URL(fileURLWithPath: arguments[6]),
                    executable: URL(fileURLWithPath: arguments[7]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[8], isDirectory: true).standardizedFileURL)
                    .runPressure(controlRoot: URL(
                        fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            case "sleep-deadline":
                guard arguments.count == 9 else {
                    throw FixtureError.invalid(
                        "sleep-deadline OUTPUT CONTROL_ROOT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[4], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[5]),
                    helper: URL(fileURLWithPath: arguments[6]),
                    executable: URL(fileURLWithPath: arguments[7]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[8], isDirectory: true).standardizedFileURL)
                    .runSleepDeadline(controlRoot: URL(
                        fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            case "scratch-reconcile":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "scratch-reconcile OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runScratchReconcile()
                FileHandle.standardOutput.write(Data(
                    "before=\(report.beforeRecover) after=\(report.afterRecover) final=\(report.afterTermination)\n".utf8))
            case "hung-deadline":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "hung-deadline OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runHungDeadline()
                for item in report.cases {
                    FileHandle.standardOutput.write(Data(
                        "\(item.name): \(item.operationState) \(item.operationErrorCode ?? "-") hung=\(item.hung?.vmState ?? "-") reattach=\(item.reattachedState ?? "-")\n".utf8))
                }
            case "share-retention":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "share-retention OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runShareRetention()
                for item in report.cases {
                    FileHandle.standardOutput.write(Data(
                        "\(item.name): \(item.operationState) \(item.operationErrorCode ?? "-") \(item.checkpoint)\n".utf8))
                }
            case "share-lifecycle":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "share-lifecycle OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runShareLifecycle()
                for step in report.steps {
                    FileHandle.standardOutput.write(Data(
                        "\(step.name): \(step.outcome) [\(step.vmState)]\n".utf8))
                }
            case "vm-api":
                guard arguments.count == 9 else {
                    throw FixtureError.invalid(
                        "vm-api OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT SOCKET")
                }
                try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .serveVMAPI(socket: URL(fileURLWithPath: arguments[8]))
            case "prepare-manager":
                guard arguments.count == 11 else {
                    throw FixtureError.invalid(
                        "prepare-manager OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT CONFIG SOCKET EXTRACTOR")
                }
                try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .prepareManager(config: URL(fileURLWithPath: arguments[8]),
                                    socket: URL(fileURLWithPath: arguments[9]),
                                    extractor: URL(fileURLWithPath: arguments[10]))
            case "share-matrix":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "share-matrix OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runShareMatrix()
                FileHandle.standardOutput.write(Data(
                    "share matrix cases: \(report.cases.map(\.profile))\n".utf8))
            case "sandbox-probe":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "sandbox-probe OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let report = try await Runner(
                    output: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runSandboxProbe()
                let failed = report.decisions.filter { $0.decision != $0.expected }
                FileHandle.standardOutput.write(Data(
                    "sandbox decisions: \(report.decisions.count), unexpected: \(failed.count)\n".utf8))
                guard failed.isEmpty, report.workerSandboxed, report.holderSandboxed,
                      report.bootstrapProfileSHA256 == report.appliedProfileSHA256 else {
                    throw FixtureError.invalid("sandbox probe: \(failed.map(\.name))")
                }
            case "sandbox-hold":
                // Confined by a generated profile; holds until stdin closes.
                _ = FileHandle.standardInput.readDataToEndOfFile()
            case "inspect-volume":
                guard arguments.count == 2 || arguments.count == 3 else {
                    throw FixtureError.invalid("inspect-volume PATH [FILE]")
                }
                if arguments.count == 3 {
                    // Prints one file's text from the volume's ext4 image.
                    let reader = try EXT4.EXT4Reader(blockDevice: FilePath(arguments[1]))
                    let data = try reader.readFile(at: FilePath(arguments[2]), count: 4096)
                    FileHandle.standardOutput.write(data)
                    break
                }
                let reader = try EXT4.EXT4Reader(
                    blockDevice: FilePath(arguments[1]))
                func text(_ path: String) -> String? {
                    guard let data = try? reader.readFile(
                        at: FilePath(path), count: 256) else { return nil }
                    return String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let inspection = VolumeInspection(
                    result: text("/result"),
                    readOnlyWriteStatus: text("/ro-write-status").flatMap(Int.init))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(inspection); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            default:
                throw FixtureError.invalid("unknown command \(command)")
            }
        } catch {
            FileHandle.standardError.write(
                Data("koala-job-volume-success-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
