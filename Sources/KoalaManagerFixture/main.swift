import Foundation
import KoalaCore
import KoalaManager
import KoalaResources
import KoalaWorker

private let timestamp = "2026-10-03T03:00:00Z"

private struct Sampler: HostResourceSampling {
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 100_000,
            availableMemoryBytes: 90_000, memoryPressure: pressure,
            filesystemCapacityBytes: 100_000,
            filesystemAvailableBytes: 90_000, filesystemDevice: 17)
    }
}

private actor Runtime: WorkerRuntimeManaging {
    let handles: [String: ManagedWorkerHandle]
    var lookup: [String: WorkerLookupResult]
    var unknownLaunches: Set<String> = []
    private(set) var launches = 0

    init(handles: [String: ManagedWorkerHandle]) {
        self.handles = handles
        self.lookup = handles.mapValues(WorkerLookupResult.found)
    }

    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        launches += 1
        if unknownLaunches.contains(request.run.id) {
            throw WorkerLaunchFailure.outcomeUnknown("fixture acknowledgement lost")
        }
        guard let handle = handles[request.run.id] else {
            throw WorkerLaunchFailure.definitelyNotStarted("fixture handle missing")
        }
        return handle
    }

    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        lookup[recovery.run.id] ?? .uncertain("fixture lookup missing")
    }

    func makeLaunchUnknown(_ runID: String) { unknownLaunches.insert(runID) }
    func setLookup(_ runID: String, _ result: WorkerLookupResult) { lookup[runID] = result }
}

private struct Control: WorkerControlCommunicating {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        response(handle, phase: .ready)
    }
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        response(handle, phase: .stopped)
    }
    private func response(
        _ handle: ManagedWorkerHandle, phase: WorkerControlPhase
    ) -> WorkerControlResponse {
        WorkerControlResponse(
            runId: handle.runID, workerInstanceId: handle.workerInstanceID,
            nonce: String(repeating: "a", count: 64),
            proof: String(repeating: "b", count: 64), phase: phase,
            lastJournalSequence: 2, helperStatus: .absent)
    }
}

private struct Journal: WorkerJournalReading {
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] {
        ["starting", "ready"].enumerated().compactMap { index, kind in
            let number = Int64(index + 1)
            guard number > sequence && number <= highWater else { return nil }
            return WorkerEventInput(
                sequence: number, type: kind, metadata: Data("{}".utf8),
                receivedAt: timestamp)
        }
    }
}

private func budget() -> ResourceBudget {
    ResourceBudget(
        minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
        minimumDiskReserveBytes: 0, diskReservePercent: 0,
        leanOverheadBytes: 100, fullOverheadBytes: 200,
        jobGrowthBytes: 10, persistentGrowthBytes: 10,
        maximumConcurrentStarts: 4, maximumConcurrentPreparations: 2,
        sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 2,
        pressureStopDeadlineSeconds: 1)
}

private func create(_ store: StateStore, id: String) async throws {
    _ = try await store.createVM(VMCreation(
        id: id, name: id, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{\"id\":\"\(id)\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-\(id)", createdAt: timestamp))
    _ = try await store.completeCreation(
        vmID: id, operationID: "create-\(id)", completedAt: timestamp)
}

private func run(_ id: String) -> RunCreation {
    RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: "worker-\(id)", createdAt: timestamp,
        leases: [], reservations: [
            RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: 100),
            RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: 100),
            RunReservation(id: "growth-\(id)", kind: .diskGrowth, bytes: 10),
        ])
}

@main struct KoalaManagerFixture {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == "suite" else {
            throw ManagerError.control("usage: koala-manager-fixture suite ROOT")
        }
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try StateStore(root: root)
        let ids = ["healthy", "uncertain", "lost"]
        for id in ids { try await create(store, id: id) }
        let handles = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            ("run-\(id)", ManagedWorkerHandle(
                runID: "run-\(id)", workerInstanceID: "worker-\(id)",
                pid: Int32(8000 + index), processStartIdentity: "\(8000 + index):1",
                controlSocket: root.appendingPathComponent("\(id).sock"),
                journal: root.appendingPathComponent("\(id).jsonl"),
                reconnectSecret: Data(repeating: UInt8(index + 1), count: 32)))
        })
        let runtime = Runtime(handles: handles)
        await runtime.makeLaunchUnknown("run-uncertain")
        let admission = try ResourceAdmissionController(
            store: store, root: root, sampler: Sampler(), budget: budget())
        let manager = LifecycleManager(
            store: store, admission: admission, runtime: runtime,
            control: Control(), journal: Journal())
        for id in ids {
            _ = try await manager.start(ManagerStartRequest(
                run: run(id), expectedFilesystemDevice: 17))
        }
        await runtime.setLookup(
            "run-uncertain", .uncertain("fixture ownership unavailable"))
        await runtime.setLookup(
            "run-lost", .confirmedAbsent(
                evidence: Data("{\"process\":\"absent\",\"lease\":\"released\"}".utf8)))
        let launchesBeforeRecovery = await runtime.launches
        let recovery = await manager.recover()
        let launchesAfterRecovery = await runtime.launches
        let vmValues = try await store.vms()
        var runValues: [RunSnapshot] = []
        var operations: [OperationSnapshot] = []
        for id in ids {
            runValues.append(try await store.run(id: "run-\(id)"))
            operations.append(try await store.operation(id: "start-\(id)"))
        }
        let report: [String: Any] = [
            "launchesBeforeRecovery": launchesBeforeRecovery,
            "launchesAfterRecovery": launchesAfterRecovery,
            "states": Dictionary(uniqueKeysWithValues: vmValues.map { ($0.id, $0.observedState.rawValue) }),
            "reservationBytes": Dictionary(uniqueKeysWithValues: runValues.map { ($0.vmID, $0.liveReservationBytes) }),
            "startOperationStates": Dictionary(uniqueKeysWithValues: zip(ids, operations).map { ($0.0, $0.1.state.rawValue) }),
            "recovery": recovery.map {
                ["vmID": $0.vmID, "state": $0.state.rawValue,
                 "error": $0.error.map { $0 as Any } ?? NSNull()]
            },
        ]
        let data = try JSONSerialization.data(
            withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
