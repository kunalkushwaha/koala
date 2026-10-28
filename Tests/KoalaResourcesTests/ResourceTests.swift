import KoalaSystem
import Foundation
import KoalaCore
import Testing
@testable import KoalaResources

private let timestamp = "2026-10-03T00:00:00Z"

private func root(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c08-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func budget(
    starts: Int = 4, preparations: Int = 2, pressureConcurrency: Int = 2,
    pressureDeadline: TimeInterval = 1
) -> ResourceBudget {
    ResourceBudget(
        minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 20,
        minimumDiskReserveBytes: 0, diskReservePercent: 20,
        leanOverheadBytes: 100, fullOverheadBytes: 200,
        jobGrowthBytes: 100, persistentGrowthBytes: 200,
        maximumConcurrentStarts: starts,
        maximumConcurrentPreparations: preparations,
        sampleMaximumAgeSeconds: 5, pressureStopConcurrency: pressureConcurrency,
        pressureStopDeadlineSeconds: pressureDeadline)
}

private final class MutableSampler: HostResourceSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostResourceSample
    init(_ value: HostResourceSample) { self.value = value }
    func set(_ update: HostResourceSample) { lock.withLock { value = update } }
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        lock.withLock {
            HostResourceSample(
                sampledAt: Date(), physicalMemoryBytes: value.physicalMemoryBytes,
                availableMemoryBytes: value.availableMemoryBytes,
                memoryPressure: pressure == .normal ? value.memoryPressure : pressure,
                filesystemCapacityBytes: value.filesystemCapacityBytes,
                filesystemAvailableBytes: value.filesystemAvailableBytes,
                filesystemDevice: value.filesystemDevice)
        }
    }
}

private actor RecordingResponder: PressureResponding {
    private(set) var calls: [(String, PressureReason)] = []
    func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult {
        calls.append((run.runID, reason))
        return .terminationUncertain
    }
}

private actor Results {
    private(set) var admitted = 0
    private(set) var rejected = 0
    func success() { admitted += 1 }
    func failure() { rejected += 1 }
}

private actor SlowResponder: PressureResponding {
    func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult {
        try? await Task.sleep(for: .milliseconds(250))
        return .confirmed
    }
}

private func sample(
    physical: Int64 = 1000, availableMemory: Int64 = 900,
    pressure: MemoryPressureSignal = .normal,
    diskCapacity: Int64 = 1000, diskAvailable: Int64 = 1000,
    device: UInt64 = 7
) -> HostResourceSample {
    HostResourceSample(
        sampledAt: Date(), physicalMemoryBytes: physical,
        availableMemoryBytes: availableMemory, memoryPressure: pressure,
        filesystemCapacityBytes: diskCapacity,
        filesystemAvailableBytes: diskAvailable, filesystemDevice: device)
}

private func createVM(
    _ store: StateStore, id: String, mode: VMMode = .job
) async throws {
    _ = try await store.createVM(VMCreation(
        id: id, name: id, mode: mode,
        cleanupPolicy: mode == .job ? .remove : .retain,
        normalizedSpec: Data("{\"id\":\"\(id)\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-\(id)", createdAt: timestamp))
    try await store.markVMStopped(id)
}

private func run(
    _ id: String, mode: VMMode = .job, guest: Int64 = 200,
    overhead: Int64 = 100, growth: Int64? = nil
) -> RunCreation {
    RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: "manager", createdAt: "2026-10-03T00:00:\(id.suffix(2))Z",
        leases: [], reservations: [
            RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: guest),
            RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: overhead),
            RunReservation(
                id: "growth-\(id)", kind: .diskGrowth,
                bytes: growth ?? (mode == .job ? 100 : 200)),
        ])
}

@Test func productionBudgetMatchesPhaseOneDecision() throws {
    try ResourceBudget.production.validate()
    #expect(ResourceBudget.production.overhead(for: .lean) == 192 * ResourceBudget.mib)
    #expect(ResourceBudget.production.overhead(for: .full) == 256 * ResourceBudget.mib)
    #expect(try ResourceBudget.production.memoryReserve(physicalBytes: 48 * ResourceBudget.gib)
            == 10_307_921_510)
    #expect(try ResourceBudget.production.diskReserve(capacityBytes: 100 * ResourceBudget.gib)
            == 2 * ResourceBudget.gib)
}

@Test func concurrentAdmissionIsAtomicAndRetainsUntilConfirmed() async throws {
    let directory = try root("race")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    for index in 0..<32 { try await createVM(store, id: String(format: "%02d", index)) }
    let fixed = MutableSampler(sample())
    let controller = try ResourceAdmissionController(
        store: store, root: directory, sampler: fixed, budget: budget())
    let results = Results()
    await withTaskGroup(of: Void.self) { group in
        for index in 0..<32 {
            group.addTask {
                do {
                    _ = try await controller.admitRun(
                        run(String(format: "%02d", index)), expectedFilesystemDevice: 7)
                    await results.success()
                } catch {
                    await results.failure()
                }
            }
        }
    }
    #expect(await results.admitted == 2)
    #expect(await results.rejected == 30)
    let reserved = try await store.resourceReservations()
    #expect(reserved.guestMemoryBytes == 400)
    #expect(reserved.hostOverheadBytes == 200)
    #expect(reserved.diskGrowthBytes == 200)

    let first = try #require(reserved.runs.first)
    // A failed probe or an uncertain lifecycle result has no release API.
    #expect(try await store.resourceReservations().runs.count == 2)
    try await store.confirmTermination(
        runID: first.runID, at: timestamp,
        evidence: Data("{\"observed\":\"stopped\",\"source\":\"worker\"}".utf8),
        operationID: "start-\(first.vmID)")
    #expect(try await store.resourceReservations().runs.count == 1)
}

@Test func preparationChargesAllocationNotLogicalCapacity() async throws {
    let directory = try root("preparation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    _ = try await store.acceptOperation(OperationAcceptance(
        id: "prepare", kind: "prepare-disk", createdAt: timestamp))
    try await store.advanceOperation(id: "prepare", state: .running, checkpoint: "reserving")
    let capacity = AdmissionCapacity(
        physicalMemoryBytes: 1000, memoryReserveBytes: 200,
        filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 1000,
        diskReserveBytes: 200)
    let request = PreparationReservationRequest(
        id: "prep-1", vmID: nil, operationID: "prepare", bytes: 128,
        capacity: capacity)
    let first = try await store.reservePreparation(request)
    let replay = try await store.reservePreparation(request)
    #expect(first.preparationBytes == 128)
    #expect(replay.preparationBytes == 128)
    await #expect(throws: StateStoreError.insufficientDisk(requested: 700, available: 672)) {
        _ = try await store.reservePreparation(PreparationReservationRequest(
            id: "prep-too-large", vmID: nil, operationID: "prepare", bytes: 700,
            capacity: capacity))
    }
    #expect(try await store.releaseOperationReservations(
        operationID: "prepare", releasedAt: timestamp) == 1)
    #expect(try await store.releaseOperationReservations(
        operationID: "prepare", releasedAt: timestamp) == 0)
    #expect(try await store.resourceReservations().preparationBytes == 0)
}

@Test func pressureFailsClosedActsOnceAndRetainsPersistentData() async throws {
    let directory = try root("pressure")
    defer { try? FileManager.default.removeItem(at: directory) }
    let sentinel = directory.appendingPathComponent("persistent.data")
    try Data("retain-me".utf8).write(to: sentinel)
    let store = try StateStore(root: directory)
    try await createVM(store, id: "01", mode: .service)
    try await createVM(store, id: "02", mode: .job)
    try await createVM(store, id: "03", mode: .job)
    let fixed = MutableSampler(sample(physical: 4000, diskCapacity: 4000, diskAvailable: 4000))
    let responder = RecordingResponder()
    let controller = try ResourceAdmissionController(
        store: store, root: directory, sampler: fixed,
        responder: responder, budget: budget(pressureConcurrency: 1))
    _ = try await controller.admitRun(
        run("01", mode: .service), expectedFilesystemDevice: 7)
    _ = try await controller.admitRun(run("02"), expectedFilesystemDevice: 7)
    await controller.noteMemoryPressure(.warning)
    let low = try await controller.inspectPressure(expectedFilesystemDevice: 7)
    #expect(low.overall == .low && low.actions.isEmpty)
    await #expect(throws: ResourceAdmissionError.pressure(.low, cause: "\(ResourceAdmissionController.memoryPressureName) is warning")) {
        _ = try await controller.admitRun(run("03"), expectedFilesystemDevice: 7)
    }
    await controller.noteMemoryPressure(.critical)
    let first = try await controller.inspectPressure(expectedFilesystemDevice: 7)
    #expect(first.overall == .critical)
    #expect(first.actions.count == 2)
    #expect(first.actions.allSatisfy { $0.result == .terminationUncertain })
    #expect(try await store.resourceReservations().runs.count == 2)
    let second = try await controller.inspectPressure(expectedFilesystemDevice: 7)
    #expect(second.actions.isEmpty)
    #expect(try Data(contentsOf: sentinel) == Data("retain-me".utf8))
    let calls = await responder.calls
    #expect(calls.first?.0 == "run-02")
}

// L01B1: DarwinResourceSampler exists only on macOS (Linux sampler: L06).
#if canImport(Darwin)
@Test func metricsKeepProvenanceAndRejectIdentityOrSymlinkConfusion() async throws {
    let directory = try root("metrics")
    defer { try? FileManager.default.removeItem(at: directory) }
    let sparse = directory.appendingPathComponent("disk.ext4")
    let descriptor = open(sparse.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    #expect(ftruncate(descriptor, 64 * 1024 * 1024) == 0)
    close(descriptor)
    let sampler = DarwinResourceSampler()
    let host = try sampler.sample(root: directory)
    let file = try sampler.fileMetrics(at: sparse, beneath: directory)
    let logical = try #require(file.logicalBytes.value)
    let allocated = try #require(file.allocatedBytes.value)
    #expect(logical == Int64(64 * 1024 * 1024))
    #expect(allocated < logical)
    let identity = try sampler.processIdentity(pid: getpid())
    let process = sampler.processMetrics(identity: identity, source: "test-process")
    #expect(process.physicalFootprint.value != nil)
    let reused = ProcessIdentity(
        pid: identity.pid, startSeconds: identity.startSeconds + 1,
        startMicroseconds: identity.startMicroseconds)
    #expect(sampler.processMetrics(
        identity: reused, source: "wrong-process").physicalFootprint.provenance == .unavailable)

    let outside = directory.deletingLastPathComponent().appendingPathComponent("outside")
    try Data("outside".utf8).write(to: outside)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    #expect(throws: ResourceAdmissionError.self) {
        _ = try sampler.fileMetrics(at: link, beneath: directory)
    }

    let reservations = ResourceReservationSnapshot(
        guestMemoryBytes: 256, hostOverheadBytes: 192,
        preparationBytes: 10, diskGrowthBytes: 20, runs: [])
    let report = try ResourceReporter.report(
        sample: host, budget: budget(), reservations: reservations,
        configuredGuestMemoryBytes: 256, guestReportedMemoryBytes: 1,
        worker: process, files: [file])
    #expect(report.configuredGuestMemory.provenance == .configured)
    #expect(report.reservedHostOverhead.provenance == .derivedReservation)
    #expect(report.worker?.physicalFootprint.provenance == .hostObserved)
    #expect(report.guestReportedMemory?.provenance == .guestReportedUntrusted)
    #expect(report.guestReportedMemory?.value == 1)
}
#endif

@Test func pressureResponderDeadlineIsEnforcedWithoutReleasingRun() async throws {
    let directory = try root("deadline")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await createVM(store, id: "01", mode: .service)
    let controller = try ResourceAdmissionController(
        store: store, root: directory,
        sampler: MutableSampler(sample(physical: 4000, diskCapacity: 4000, diskAvailable: 4000)),
        responder: SlowResponder(),
        budget: budget(pressureConcurrency: 1, pressureDeadline: 0.02))
    _ = try await controller.admitRun(
        run("01", mode: .service), expectedFilesystemDevice: 7)
    await controller.noteMemoryPressure(.critical)
    let start = ContinuousClock.now
    let report = try await controller.inspectPressure(expectedFilesystemDevice: 7)
    let elapsed = start.duration(to: .now)
    // The result below proves the 20 ms deadline won over the responder's
    // 250 ms result. Keep only a generous wall-clock liveness ceiling here:
    // a full package run can deschedule both racing tasks under host load
    // (W08C: 2.8–3.1 s observed with Spotlight indexing at full CPU).
    #expect(elapsed < .seconds(10))
    #expect(report.actions.first?.result == .terminationUncertain)
    #expect(try await store.resourceReservations().runs.count == 1)
}

// MARK: W10C: the live pressure level, not the last dispatch event
// L01B1: DarwinResourceSampler exists only on macOS (Linux sampler: L06).
#if canImport(Darwin)

@Test func liveLevelReplacesTheLastDispatchEvent() throws {
    let map = DarwinResourceSampler.memoryPressure(level:fallback:)
    #expect(map(1, .warning) == .normal)      // the missed "back to normal"
    #expect(map(1, .critical) == .normal)
    #expect(map(2, .normal) == .warning)
    #expect(map(4, .normal) == .critical)
    #expect(map(nil, .warning) == .warning)   // unavailable: the dispatch signal, as before
    #expect(map(3, .critical) == .critical)
    #expect(map(0, .normal) == .normal)
}

@Test func admissionFollowsTheLiveLevelAfterAStuckWarning() async throws {
    let directory = try root("w10c")
    defer { try? FileManager.default.removeItem(at: directory) }
    var status = stat()
    #expect(stat(directory.path, &status) == 0)
    let device = UInt64(status.st_dev)
    let store = try StateStore(root: directory)
    try await createVM(store, id: "01")
    try await createVM(store, id: "02")
    final class Level: @unchecked Sendable { var value: Int32? = 1 }
    let level = Level()
    let controller = try ResourceAdmissionController(
        store: store, root: directory,
        sampler: DarwinResourceSampler(pressureLevel: { level.value }),
        // No reserves: this Mac's own memory and disk must not decide this test.
        budget: ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
            minimumDiskReserveBytes: 0, diskReservePercent: 0,
            leanOverheadBytes: 100, fullOverheadBytes: 200,
            jobGrowthBytes: 100, persistentGrowthBytes: 200,
            maximumConcurrentStarts: 4, maximumConcurrentPreparations: 2,
            sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 2,
            pressureStopDeadlineSeconds: 1))
    // The last dispatch event was a warning, and "normal" never arrived.
    await controller.noteMemoryPressure(.warning)
    _ = try await controller.admitRun(run("01"), expectedFilesystemDevice: device)
    // While macOS really reports a warning, admission refuses and says why.
    level.value = 2
    await #expect(throws: ResourceAdmissionError.pressure(.low, cause: "\(ResourceAdmissionController.memoryPressureName) is warning")) {
        _ = try await controller.admitRun(run("02"), expectedFilesystemDevice: device)
    }
    // Back to normal: admitted again, without a new dispatch event.
    level.value = 1
    _ = try await controller.admitRun(run("02"), expectedFilesystemDevice: device)
    // The kernel level unavailable: the dispatch signal decides, as before.
    level.value = nil
    #expect(try DarwinResourceSampler(pressureLevel: { nil }).sample(root: directory, pressure: .warning)
            .memoryPressure == .warning)
}

@Test func productionSamplerReportsTheKernelLevel() throws {
    let directory = try root("w10c-host")
    defer { try? FileManager.default.removeItem(at: directory) }
    let before = DarwinResourceSampler.kernelPressureLevel()
    #expect(before != nil, "kern.memorystatus_vm_pressure_level is readable")
    // A deliberately stale signal; the sampler must report the kernel's level.
    let sampled = try DarwinResourceSampler().sample(root: directory, pressure: .critical).memoryPressure
    let after = DarwinResourceSampler.kernelPressureLevel()
    let expected = Set([before, after].map { DarwinResourceSampler.memoryPressure(level: $0, fallback: .unavailable) })
    #expect(expected.contains(sampled), "sampled \(sampled), kernel \(String(describing: before))/\(String(describing: after))")
    print("W10C host: kern.memorystatus_vm_pressure_level=\(before.map(String.init) ?? "nil") sampled=\(sampled)")
}
#endif

@Test func diskPressureNamesDiskSpace() {
    let levels: (memory: PressureLevel, disk: PressureLevel, overall: PressureLevel) = (.normal, .critical, .critical)
    #expect(ResourceAdmissionController.cause(sample: sample(), levels: levels)
            == "free disk space is at or below Koala's reserve")
    #expect(ResourceAdmissionController.cause(sample: sample(), levels: (.normal, .low, .low))
            .hasPrefix("free disk space is too low"))
    #expect(ResourceAdmissionController.cause(sample: sample(pressure: .critical), levels: (.critical, .low, .critical))
            == "\(ResourceAdmissionController.memoryPressureName) is critical")
    // The exact words per platform (L06B: Linux names PSI).
    #if canImport(Darwin)
    #expect(ResourceAdmissionController.memoryPressureName == "macOS memory pressure")
    #else
    #expect(ResourceAdmissionController.memoryPressureName == "Linux memory pressure (PSI)")
    #endif
}


#if canImport(Darwin)
// W17A: rusage CPU times are Mach ticks; the sampler reports nanoseconds.
@Test func processCPUTimeIsInNanoseconds() throws {
    #expect(DarwinResourceSampler.nanoseconds(
        machTicks: 3, timebase: mach_timebase_info_data_t(numer: 125, denom: 3)) == 125)
    #expect(DarwinResourceSampler.nanoseconds(
        machTicks: 7, timebase: mach_timebase_info_data_t(numer: 1, denom: 1)) == 7)
    #expect(DarwinResourceSampler.nanoseconds(
        machTicks: .max, timebase: mach_timebase_info_data_t(numer: 125, denom: 3)) == nil)
    #expect(DarwinResourceSampler.nanoseconds(
        machTicks: 1, timebase: mach_timebase_info_data_t(numer: 0, denom: 0)) == nil)
    // This process's own CPU time agrees with getrusage within 50 ms.
    let start = Date(); var x = 0.0
    while Date().timeIntervalSince(start) < 0.3 { x += sin(x) + 1 }
    let sampler = DarwinResourceSampler()
    let metrics = sampler.processMetrics(identity: try sampler.processIdentity(pid: getpid()), source: "self")
    var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
    let expected = (Int64(usage.ru_utime.tv_sec) * 1_000_000 + Int64(usage.ru_utime.tv_usec)) * 1_000
    let measured = try #require(metrics.userCPUTime.value)
    #expect(abs(measured - expected) < 50_000_000, "measured \(measured) ns, getrusage \(expected) ns, \(x)")
}
#endif

// W18: the capacity report uses the store's formulas, says why admission
// would refuse, and never acts (no VM stopped, no start cancelled).
@Test func capacityReportFollowsTheAdmissionRules() async throws {
    let directory = try root("capacity")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await createVM(store, id: "01")
    let fixed = MutableSampler(sample())
    let responder = RecordingResponder()
    let controller = try ResourceAdmissionController(
        store: store, root: directory, sampler: fixed, responder: responder, budget: budget())

    let empty = try await controller.capacity(expectedFilesystemDevice: 7)
    #expect(empty.acceptingNewVMs && empty.reason == nil && empty.runningVMs == 0)
    #expect(empty.memory.physicalBytes == 1000 && empty.memory.hostReserveBytes == 200)
    #expect(empty.memory.reservedBytes == 0 && empty.memory.availableBytes == 800)
    #expect(empty.memory.leanOverheadBytes == 100 && empty.memory.fullOverheadBytes == 200)
    #expect(empty.disk.freeBytes == 1000 && empty.disk.hostReserveBytes == 200 && empty.disk.availableBytes == 800)

    // One job run: 200 guest + 100 overhead, 100 disk growth.
    _ = try await controller.admitRun(run("01"), expectedFilesystemDevice: 7)
    let one = try await controller.capacity(expectedFilesystemDevice: 7)
    #expect(one.runningVMs == 1 && one.memory.reservedBytes == 300 && one.memory.availableBytes == 500)
    #expect(one.disk.promisedBytes == 100 && one.disk.availableBytes == 700)

    // Free disk above the reserve but below reserve + promises: low.
    fixed.set(sample(diskAvailable: 250))
    let low = try await controller.capacity(expectedFilesystemDevice: 7)
    #expect(!low.acceptingNewVMs && low.disk.availableBytes == 0)
    #expect(low.reason == "free disk space is too low for the space already promised to running VMs and preparations")
    // At or below the reserve: critical. Still read-only.
    fixed.set(sample(diskAvailable: 150))
    let critical = try await controller.capacity(expectedFilesystemDevice: 7)
    #expect(!critical.acceptingNewVMs && critical.reason == "free disk space is at or below Koala's reserve")
    fixed.set(sample(pressure: .warning))
    let pressured = try await controller.capacity(expectedFilesystemDevice: 7)
    #expect(!pressured.acceptingNewVMs && pressured.memory.pressure == "warning")
    #expect(pressured.reason == "\(ResourceAdmissionController.memoryPressureName) is warning")
    #expect(await responder.calls.isEmpty, "reading capacity must not stop VMs")
    #expect(try await store.resourceReservations().runs.count == 1)

    // Reservations above what's left floor at zero.
    fixed.set(sample(physical: 300))  // 300 − 60 reserve − 300 reserved < 0
    #expect(try await controller.capacity(expectedFilesystemDevice: 7).memory.availableBytes == 0)
    // A sample from another filesystem is refused, not reported.
    await #expect(throws: ResourceAdmissionError.self) {
        _ = try await controller.capacity(expectedFilesystemDevice: 8)
    }
}
