import Foundation
import KoalaSystem
import KoalaAPI
import KoalaConfiguration
@_spi(Testing) import KoalaCore
@_spi(Testing) @testable import KoalaJobs
import Testing

private let jobDate = Date(timeIntervalSince1970: 1_800_000_000)

private struct FixedClock: JobOrchestrationClock {
    func now() -> Date { jobDate }
    func sleep(until deadline: Date) async throws { _ = deadline }
}

private actor SuccessfulBackend: JobOrchestrationBackend {
    private(set) var runs = 0
    private(set) var cancellations = 0

    func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        runs += 1
        return .terminal(
            state: .succeeded, checkpoint: "cleanup-complete",
            result: JobOperationResult(
                identity: intent.identity, vmState: "Deleted",
                executionState: "exited", executionReason: "exited",
                cleanupState: "done", infrastructureState: "completed"),
            errorCode: nil)
    }

    func cancel(_ intent: JobIntentSnapshot) async {
        _ = intent
        cancellations += 1
    }
}

private actor RetryThenSuccessBackend: JobOrchestrationBackend {
    private(set) var runs = 0
    func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        runs += 1
        let result = JobOperationResult(
            identity: intent.identity,
            cleanupState: runs == 1 ? "retrying" : "done",
            infrastructureState: runs == 1 ? "cleanup-retrying" : "completed")
        if runs == 1 {
            return .retry(
                checkpoint: "cleanup-retrying", result: result,
                errorCode: "CLEANUP_RETRY")
        }
        return .terminal(
            state: .succeeded, checkpoint: "cleanup-complete",
            result: result, errorCode: nil)
    }
    func cancel(_ intent: JobIntentSnapshot) async { _ = intent }
}

private actor SlowSuccessfulBackend: JobOrchestrationBackend {
    private(set) var runs = 0
    func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        runs += 1
        try? await Task.sleep(for: .milliseconds(50))
        return .terminal(
            state: .succeeded, checkpoint: "cleanup-complete",
            result: JobOperationResult(
                identity: intent.identity, cleanupState: "done",
                infrastructureState: "completed"), errorCode: nil)
    }
    func cancel(_ intent: JobIntentSnapshot) async { _ = intent }
}

private actor InvalidThenSuccessfulBackend: JobOrchestrationBackend {
    private(set) var runs = 0
    private(set) var observedPersistedFallback = false

    func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        runs += 1
        if runs == 1 {
            return .terminal(
                state: .succeeded, checkpoint: "cleanup-complete",
                result: JobOperationResult(
                    identity: identity("foreign"), cleanupState: "done",
                    infrastructureState: "completed"), errorCode: nil)
        }
        observedPersistedFallback = intent.attemptCount == 1
            && intent.lastError == "JOB_COORDINATOR_FAILED"
        return .terminal(
            state: .succeeded, checkpoint: "cleanup-complete",
            result: JobOperationResult(
                identity: intent.identity, cleanupState: "done",
                infrastructureState: "completed"), errorCode: nil)
    }

    func cancel(_ intent: JobIntentSnapshot) async { _ = intent }
}

private func root(_ name: String) throws -> URL {
    let value = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w03c1-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
    return value
}

private func jobBody(name: String = "build") -> Data {
    Data((
        "{\"image\":{\"kind\":\"oci\",\"platform\":\"\(HostPlatform.guest)\"," +
        "\"reference\":\"alpine:3.22\"},\"mode\":\"job\",\"name\":\"\(name)\"}"
    ).utf8)
}

private func request(
    body: Data = jobBody(), key: String? = nil, requestID: String = "request-1"
) -> APIRequest {
    var headers = ["content-type": "application/json"]
    if let key { headers["idempotency-key"] = key }
    return APIRequest(
        method: "POST", path: "/v1/jobs", headers: headers,
        body: body, requestID: requestID)
}

private func identity(_ suffix: String) -> JobIdentity {
    JobIdentity(
        operationID: "operation-\(suffix)", vmID: "vm-\(suffix)",
        runID: "run-\(suffix)", createOperationID: "create-\(suffix)",
        startOperationID: "start-\(suffix)", executionID: "execution-\(suffix)",
        executionOperationID: "execution-operation-\(suffix)",
        writableDiskID: "disk-\(suffix)")
}

@Test func stateV5MigrationMatchesFrozenContract() async throws {
    let testFile = URL(fileURLWithPath: #filePath)
    let repository = testFile.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 5) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v5.sql")))
    let directory = try root("migration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == StateStore.supportedSchemaVersion)
    #expect(inspection.integrityCheck == "ok")
    #expect(inspection.foreignKeyViolationCount == 0)
}

@Test func acceptanceAndKeyedReplayKeepOneDurableIdentity() async throws {
    let directory = try root("replay")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let spec = try ConfigurationParser.validateVMSpec(jobBody()).canonicalData
    let accepted = try await store.acceptJob(JobAcceptance(
        identity: identity("one"), canonicalSpec: spec,
        requestDigest: "digest-one", resultJSON: Data("{\"schemaVersion\":1}".utf8),
        createdAt: "2027-01-15T08:00:00.000Z", idempotencyScope: JobService.scope,
        idempotencyKey: "key"))
    let replay = try await store.acceptJob(JobAcceptance(
        identity: identity("two"), canonicalSpec: spec,
        requestDigest: "digest-one", resultJSON: Data("{\"schemaVersion\":1}".utf8),
        createdAt: "2027-01-15T08:00:01.000Z", idempotencyScope: JobService.scope,
        idempotencyKey: "key"))

    #expect(!accepted.replayed)
    #expect(replay.replayed)
    #expect(replay.intent.identity == accepted.intent.identity)
    #expect(try await store.pendingJobIntents().count == 1)
    await #expect(throws: StateStoreError.idempotencyConflict) {
        _ = try await store.acceptJob(JobAcceptance(
            identity: identity("three"), canonicalSpec: spec,
            requestDigest: "changed", resultJSON: Data("{}".utf8),
            createdAt: "2027-01-15T08:00:02.000Z", idempotencyScope: JobService.scope,
            idempotencyKey: "key"))
    }
}

@Test func routeReturnsReceiptAndCoordinatorCompletesDurableOperation() async throws {
    let directory = try root("route")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let backend = SuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    let service = JobService(store: store, coordinator: coordinator, clock: FixedClock())
    let router = APIRouter(routes: JobRoutes.routes(service: service))

    let first = await router.route(request(key: "same"))
    #expect(first.status == 202)
    let receipt = try JSONDecoder().decode(JobReceipt.self, from: first.body)
    #expect(first.headers["Location"] == "/v1/operations/\(receipt.operationId)")
    await coordinator.waitUntilIdle()
    let operation = try await store.operation(id: receipt.operationId)
    #expect(operation.state == .succeeded)
    let result = try #require(operation.resultJSON)
    let object = try #require(
        JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
    #expect(object.keys.contains("vmState"))
    #expect(object.keys.contains("executionState"))
    #expect(object.keys.contains("executionReason"))
    #expect(object.keys.contains("cleanupState"))
    #expect(await backend.runs == 1)

    let replay = await router.route(request(key: "same", requestID: "request-2"))
    let replayReceipt = try JSONDecoder().decode(JobReceipt.self, from: replay.body)
    #expect(replayReceipt.operationId == receipt.operationId)
    #expect(replayReceipt.vmId == receipt.vmId)
    #expect(replayReceipt.replayed)
    #expect(await backend.runs == 1)
    #expect(try await store.pruneExpiredIdempotencyKeys(
        at: "2027-01-16T07:59:59.000Z") == 0)
    #expect(try await store.pruneExpiredIdempotencyKeys(
        at: "2027-01-16T08:00:01.000Z") == 1)
}

@Test func concurrentKeyedSubmissionsScheduleOneBackendPass() async throws {
    let directory = try root("concurrent")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let backend = SlowSuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    let service = JobService(store: store, coordinator: coordinator, clock: FixedClock())

    let receipts = await withTaskGroup(of: JobReceipt?.self) { group in
        for index in 0..<12 {
            group.addTask {
                try? await service.submit(request(
                    key: "concurrent", requestID: "request-\(index)"))
            }
        }
        var values: [JobReceipt] = []
        for await receipt in group { if let receipt { values.append(receipt) } }
        return values
    }
    #expect(receipts.count == 12)
    #expect(Set(receipts.map(\.operationId)).count == 1)
    #expect(Set(receipts.map(\.vmId)).count == 1)
    #expect(receipts.filter(\.replayed).count == 11)
    await coordinator.waitUntilIdle()
    #expect(await backend.runs == 1)
}

@Test func inconsistentBackendResultPersistsRetryBeforeRecovery() async throws {
    let directory = try root("invalid-backend")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let backend = InvalidThenSuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    let service = JobService(store: store, coordinator: coordinator, clock: FixedClock())

    let receipt = try await service.submit(request(key: "invalid-backend"))
    await coordinator.waitUntilIdle()

    #expect(await backend.runs == 2)
    #expect(await backend.observedPersistedFallback)
    #expect(try await store.operation(id: receipt.operationId).state == .succeeded)
    #expect(try await store.jobIntent(operationID: receipt.operationId).state == "done")
}

@Test func startupResumesAcceptedIntentAndCancellationNotifiesBackend() async throws {
    let directory = try root("restart")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let jobIdentity = identity("restart")
    _ = try await store.acceptJob(JobAcceptance(
        identity: jobIdentity,
        canonicalSpec: try ConfigurationParser.validateVMSpec(jobBody()).canonicalData,
        requestDigest: "restart-digest",
        resultJSON: Data("{\"schemaVersion\":1}".utf8),
        createdAt: "2027-01-15T08:00:00.000Z"))
    _ = try await store.requestOperationCancellation(id: jobIdentity.operationID)

    let backend = SuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    try await coordinator.start()
    await coordinator.waitUntilIdle()

    #expect(await backend.cancellations == 1)
    #expect(await backend.runs == 1)
    #expect(try await store.operation(id: jobIdentity.operationID).state == .succeeded)
    #expect(try await store.pendingJobIntents().isEmpty)
}

@Test func persistedRetryCheckpointResumesAndBackoffSurvivesRestart() async throws {
    let directory = try root("retry")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let jobIdentity = identity("retry")
    let acceptedResult = JobOperationResult(
        identity: jobIdentity, infrastructureState: "accepted")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    _ = try await store.acceptJob(JobAcceptance(
        identity: jobIdentity,
        canonicalSpec: try ConfigurationParser.validateVMSpec(jobBody()).canonicalData,
        requestDigest: "retry-digest", resultJSON: try encoder.encode(acceptedResult),
        createdAt: "2027-01-15T08:00:00.000Z"))
    _ = try await store.recordJobRetry(
        operationID: jobIdentity.operationID, checkpoint: "termination-unknown",
        retryAfter: "2027-01-15T08:00:30.000Z", errorCode: "TERMINATION_UNKNOWN",
        resultJSON: try encoder.encode(JobOperationResult(
            identity: jobIdentity, vmState: "TerminationUnknown",
            cleanupState: "waiting_termination",
            infrastructureState: "termination-uncertain")),
        updatedAt: "2027-01-15T08:00:00.000Z")

    let backend = RetryThenSuccessBackend()
    let replacement = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    try await replacement.start()
    await replacement.waitUntilIdle()

    #expect(await backend.runs == 2)
    #expect(try await store.operation(id: jobIdentity.operationID).state == .succeeded)
    #expect(try await store.jobIntent(operationID: jobIdentity.operationID).state == "done")
}

@Test func operationCancellationObserverUsesDurableIdentityOnce() async throws {
    let directory = try root("cancel")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let jobIdentity = identity("cancel")
    _ = try await store.acceptJob(JobAcceptance(
        identity: jobIdentity,
        canonicalSpec: try ConfigurationParser.validateVMSpec(jobBody()).canonicalData,
        requestDigest: "cancel-digest", resultJSON: Data("{}".utf8),
        createdAt: "2027-01-15T08:00:00.000Z"))
    let backend = SuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(
        store: store, backend: backend, clock: FixedClock())
    let operations = OperationService(
        store: store, cancellationObserver: coordinator)

    let receipt = try await operations.cancel(id: jobIdentity.operationID)
    #expect(receipt.cancellationAccepted)
    await coordinator.waitUntilIdle()
    #expect(await backend.cancellations == 1)
    #expect(await backend.runs == 1)
    #expect(try await store.operation(id: jobIdentity.operationID).cancelRequested)
}

@Test func routeRejectsNonJobUnknownAndDuplicateFieldsBeforeAcceptance() async throws {
    let directory = try root("invalid")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let backend = SuccessfulBackend()
    let coordinator = JobOrchestrationCoordinator(store: store, backend: backend)
    let service = JobService(store: store, coordinator: coordinator)
    let router = APIRouter(routes: JobRoutes.routes(service: service))

    let nonJob = Data(String(decoding: jobBody(), as: UTF8.self)
        .replacingOccurrences(of: "\"mode\":\"job\"", with: "\"mode\":\"service\"").utf8)
    #expect(await router.route(request(body: nonJob)).status == 400)
    #expect(await router.route(request(body: Data("{\"mode\":\"job\",\"mode\":\"job\"}".utf8))).status == 400)
    #expect(await router.route(request(body: Data("{\"unknown\":true}".utf8))).status == 400)
    #expect(try await store.pendingJobIntents().isEmpty)
    #expect(await backend.runs == 0)
}
