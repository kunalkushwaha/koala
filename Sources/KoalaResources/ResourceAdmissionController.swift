import Foundation
import KoalaCore

private actor StopDeadlineRace {
    private var result: PressureStopResult?
    private var continuation: CheckedContinuation<PressureStopResult, Never>?

    func wait() async -> PressureStopResult {
        if let result { return result }
        return await withCheckedContinuation { continuation = $0 }
    }

    func resolve(_ value: PressureStopResult) {
        guard result == nil else { return }
        result = value
        continuation?.resume(returning: value)
        continuation = nil
    }
}

private func requestBoundedStop(
    responder: any PressureResponding, run: LiveRunReservation,
    reason: PressureReason, deadline: Date
) async -> PressureStopResult {
    let race = StopDeadlineRace()
    Task<Void, Never> {
        let value = await responder.requestStop(run: run, reason: reason, deadline: deadline)
        await race.resolve(value)
    }
    Task<Void, Never> {
        let seconds = max(0, deadline.timeIntervalSinceNow)
        try? await Task.sleep(for: .seconds(seconds))
        await race.resolve(.terminationUncertain)
    }
    return await race.wait()
}

public actor ResourceAdmissionController {
    private let store: StateStore
    private let root: URL
    private let sampler: any HostResourceSampling
    private let responder: any PressureResponding
    private let budget: ResourceBudget
    private let startPermits: AsyncPermitPool
    private let preparationPermits: AsyncPermitPool
    private var memorySignal: MemoryPressureSignal = .normal
    private var actedRunIDs: Set<String> = []

    public init(
        store: StateStore, root: URL, sampler: any HostResourceSampling,
        responder: any PressureResponding = NoopPressureResponder(),
        budget: ResourceBudget = .production
    ) throws {
        try budget.validate()
        self.store = store
        self.root = root.standardizedFileURL
        self.sampler = sampler
        self.responder = responder
        self.budget = budget
        self.startPermits = AsyncPermitPool(limit: budget.maximumConcurrentStarts)
        self.preparationPermits = AsyncPermitPool(
            limit: budget.maximumConcurrentPreparations)
    }

    public func noteMemoryPressure(_ signal: MemoryPressureSignal) {
        memorySignal = signal
    }

    public func admitRun(
        _ request: RunCreation, expectedFilesystemDevice: UInt64
    ) async throws -> AdmissionDecision {
        let permit: UUID
        do { permit = try await startPermits.acquire() }
        catch { throw ResourceAdmissionError.cancelled }
        if Task.isCancelled {
            await startPermits.release(permit)
            throw ResourceAdmissionError.cancelled
        }
        do {
            let sample = try freshSample(expectedFilesystemDevice: expectedFilesystemDevice)
            let before = try await store.resourceReservations()
            let levels = try pressureLevels(sample: sample, reservations: before)
            guard levels.overall == .normal else {
                throw ResourceAdmissionError.pressure(
                    levels.overall, cause: Self.cause(sample: sample, levels: levels))
            }
            let capacity = try admissionCapacity(sample)
            _ = try await store.beginAdmittedRun(request, capacity: capacity)
            let after = try await store.resourceReservations()
            await startPermits.release(permit)
            return AdmissionDecision(sample: sample, reservations: after)
        } catch {
            await startPermits.release(permit)
            throw error
        }
    }

    public func reservePreparation(
        id: String, vmID: String?, operationID: String, bytes: Int64,
        expectedFilesystemDevice: UInt64
    ) async throws -> AdmissionDecision {
        let permit: UUID
        do { permit = try await preparationPermits.acquire() }
        catch { throw ResourceAdmissionError.cancelled }
        if Task.isCancelled {
            await preparationPermits.release(permit)
            throw ResourceAdmissionError.cancelled
        }
        do {
            let sample = try freshSample(expectedFilesystemDevice: expectedFilesystemDevice)
            let before = try await store.resourceReservations()
            let levels = try pressureLevels(sample: sample, reservations: before)
            guard levels.overall == .normal else {
                throw ResourceAdmissionError.pressure(
                    levels.overall, cause: Self.cause(sample: sample, levels: levels))
            }
            let capacity = try admissionCapacity(sample)
            let after = try await store.reservePreparation(PreparationReservationRequest(
                id: id, vmID: vmID, operationID: operationID, bytes: bytes,
                capacity: capacity))
            await preparationPermits.release(permit)
            return AdmissionDecision(sample: sample, reservations: after)
        } catch {
            await preparationPermits.release(permit)
            throw error
        }
    }

    public func inspectPressure(
        expectedFilesystemDevice: UInt64, actualENOSPC: Bool = false
    ) async throws -> PressureReport {
        let sample = try freshSample(expectedFilesystemDevice: expectedFilesystemDevice)
        let reservations = try await store.resourceReservations()
        var levels = try pressureLevels(sample: sample, reservations: reservations)
        if actualENOSPC { levels.disk = .critical }
        levels.overall = worst(levels.memory, levels.disk)

        guard levels.overall != .normal else {
            actedRunIDs.removeAll()
            return PressureReport(
                memory: levels.memory, disk: levels.disk,
                overall: levels.overall, actions: [])
        }
        if levels.overall == .low || levels.overall == .unavailable {
            return PressureReport(
                memory: levels.memory, disk: levels.disk,
                overall: levels.overall, actions: [])
        }

        await startPermits.cancelAll()
        await preparationPermits.cancelAll()
        let reason: PressureReason = levels.memory == .critical ? .memory : .disk
        let candidates = reservations.runs
            .filter { reason == .memory || $0.diskGrowthBytes > 0 }
            .filter { !actedRunIDs.contains($0.runID) }
            .sorted(by: pressureOrder)
        var actions: [PressureAction] = []
        for start in stride(from: 0, to: candidates.count,
                            by: budget.pressureStopConcurrency) {
            let end = min(start + budget.pressureStopConcurrency, candidates.count)
            let batch = Array(candidates[start..<end])
            let deadline = Date().addingTimeInterval(budget.pressureStopDeadlineSeconds)
            for run in batch { actedRunIDs.insert(run.runID) }
            let results = await withTaskGroup(
                of: PressureAction.self, returning: [PressureAction].self
            ) { group in
                for run in batch {
                    group.addTask { [responder] in
                        let result = await requestBoundedStop(
                            responder: responder, run: run,
                            reason: reason, deadline: deadline)
                        return PressureAction(runID: run.runID, reason: reason, result: result)
                    }
                }
                var values: [PressureAction] = []
                for await value in group { values.append(value) }
                return values.sorted { $0.runID < $1.runID }
            }
            actions.append(contentsOf: results)
            if end < candidates.count {
                let refreshed = try freshSample(
                    expectedFilesystemDevice: expectedFilesystemDevice)
                let current = try await store.resourceReservations()
                let refreshedLevels = try pressureLevels(
                    sample: refreshed, reservations: current)
                if refreshedLevels.overall != .critical { break }
            }
        }
        return PressureReport(
            memory: levels.memory, disk: levels.disk,
            overall: levels.overall, actions: actions)
    }

    /// W18: the figures admission decides by, as they are now. Read-only,
    /// unlike `inspectPressure`: no permit is taken or cancelled and no VM is
    /// asked to stop. The limits are the store's (`beginAdmittedRun`), and the
    /// refusal reason is `cause`, the same words as a refused start.
    public func capacity(expectedFilesystemDevice: UInt64) async throws -> AdmissionCapacityReport {
        let sample = try freshSample(expectedFilesystemDevice: expectedFilesystemDevice)
        let reservations = try await store.resourceReservations()
        let levels = try pressureLevels(sample: sample, reservations: reservations)
        let limits = try admissionCapacity(sample)
        let (reserved, memoryOverflow) = reservations.guestMemoryBytes.addingReportingOverflow(
            reservations.hostOverheadBytes)
        let (promised, diskOverflow) = reservations.preparationBytes.addingReportingOverflow(
            reservations.diskGrowthBytes)
        guard !memoryOverflow, !diskOverflow else { throw ResourceAdmissionError.arithmeticOverflow }
        let accepting = levels.overall == .normal
        return AdmissionCapacityReport(
            acceptingNewVMs: accepting,
            reason: accepting ? nil : Self.cause(sample: sample, levels: levels),
            runningVMs: reservations.runs.count,
            memory: .init(
                physicalBytes: sample.physicalMemoryBytes, hostReserveBytes: limits.memoryReserveBytes,
                reservedBytes: reserved,
                availableBytes: max(0, sample.physicalMemoryBytes - limits.memoryReserveBytes - reserved),
                pressure: sample.memoryPressure.rawValue, pressureSource: Self.memoryPressureName,
                leanOverheadBytes: budget.leanOverheadBytes, fullOverheadBytes: budget.fullOverheadBytes),
            disk: .init(
                capacityBytes: sample.filesystemCapacityBytes, freeBytes: sample.filesystemAvailableBytes,
                hostReserveBytes: limits.diskReserveBytes, promisedBytes: promised,
                availableBytes: max(0, sample.filesystemAvailableBytes - limits.diskReserveBytes - promised)))
    }

    private func freshSample(expectedFilesystemDevice: UInt64) throws -> HostResourceSample {
        let sample = try sampler.sample(root: root, pressure: memorySignal)
        guard sample.physicalMemoryBytes > 0, sample.availableMemoryBytes >= 0,
              sample.filesystemCapacityBytes > 0,
              sample.filesystemAvailableBytes >= 0,
              sample.filesystemAvailableBytes <= sample.filesystemCapacityBytes else {
            throw ResourceAdmissionError.invalidSample("out-of-range value")
        }
        guard Date().timeIntervalSince(sample.sampledAt) <= budget.sampleMaximumAgeSeconds,
              sample.sampledAt.timeIntervalSinceNow <= 1 else {
            throw ResourceAdmissionError.staleSample
        }
        guard sample.filesystemDevice == expectedFilesystemDevice else {
            throw ResourceAdmissionError.filesystemMismatch(
                expected: expectedFilesystemDevice, actual: sample.filesystemDevice)
        }
        return sample
    }

    private func admissionCapacity(_ sample: HostResourceSample) throws -> AdmissionCapacity {
        AdmissionCapacity(
            physicalMemoryBytes: sample.physicalMemoryBytes,
            memoryReserveBytes: try budget.memoryReserve(
                physicalBytes: sample.physicalMemoryBytes),
            filesystemCapacityBytes: sample.filesystemCapacityBytes,
            filesystemAvailableBytes: sample.filesystemAvailableBytes,
            diskReserveBytes: try budget.diskReserve(
                capacityBytes: sample.filesystemCapacityBytes))
    }

    /// L06B: what the host's memory pressure signal is called.
    #if canImport(Darwin)
    static let memoryPressureName = "macOS memory pressure"
    #else
    static let memoryPressureName = "Linux memory pressure (PSI)"
    #endif

    /// W10C: which resource refused, in words the user can act on.
    static func cause(
        sample: HostResourceSample,
        levels: (memory: PressureLevel, disk: PressureLevel, overall: PressureLevel)
    ) -> String {
        if levels.memory != .normal { return "\(memoryPressureName) is \(sample.memoryPressure.rawValue)" }
        return levels.disk == .critical
            ? "free disk space is at or below Koala's reserve"
            : "free disk space is too low for the space already promised to running VMs and preparations"
    }

    private func pressureLevels(
        sample: HostResourceSample, reservations: ResourceReservationSnapshot
    ) throws -> (memory: PressureLevel, disk: PressureLevel, overall: PressureLevel) {
        let memory: PressureLevel
        switch sample.memoryPressure {
        case .normal: memory = .normal
        case .warning: memory = .low
        case .critical: memory = .critical
        case .unavailable: memory = .unavailable
        }
        let reserve = try budget.diskReserve(capacityBytes: sample.filesystemCapacityBytes)
        let (promises, overflow) = reservations.preparationBytes.addingReportingOverflow(
            reservations.diskGrowthBytes)
        guard !overflow else { throw ResourceAdmissionError.arithmeticOverflow }
        let disk: PressureLevel
        if sample.filesystemAvailableBytes <= reserve {
            disk = .critical
        } else {
            let (threshold, thresholdOverflow) = reserve.addingReportingOverflow(promises)
            guard !thresholdOverflow else { throw ResourceAdmissionError.arithmeticOverflow }
            disk = sample.filesystemAvailableBytes <= threshold ? .low : .normal
        }
        return (memory, disk, worst(memory, disk))
    }

    private func worst(_ lhs: PressureLevel, _ rhs: PressureLevel) -> PressureLevel {
        func rank(_ value: PressureLevel) -> Int {
            switch value {
            case .normal: 0
            case .low: 1
            case .unavailable: 2
            case .critical: 3
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
    }

    private func pressureOrder(_ lhs: LiveRunReservation, _ rhs: LiveRunReservation) -> Bool {
        func rank(_ mode: VMMode) -> Int {
            switch mode {
            case .job: 0
            case .service: 1
            case .environment: 2
            }
        }
        if rank(lhs.mode) != rank(rhs.mode) { return rank(lhs.mode) < rank(rhs.mode) }
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt > rhs.startedAt }
        return lhs.runID < rhs.runID
    }
}
