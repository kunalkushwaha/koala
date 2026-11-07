import Foundation
import Testing
@_spi(Testing) @testable import KoalaAPI
import KoalaCore

private func temporaryRoot(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c02-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func body(_ string: String) -> Data { Data(string.utf8) }

private func errorCode(_ response: APIResponse) throws -> String? {
    let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
    return (object?["error"] as? [String: Any])?["code"] as? String
}

@Test func strictJSONRejectsDuplicateAndUnknownKeys() throws {
    #expect(throws: StrictJSONError.duplicateKey("nested")) {
        try StrictJSON.canonicalObject(body("{\"a\":{\"nested\":1,\"nested\":2}}"))
    }
    #expect(throws: StrictJSONError.unknownField("typo")) {
        try StrictJSON.canonicalObject(
            body("{\"allowed\":1,\"typo\":2}"), allowedTopLevelKeys: ["allowed"])
    }
    let first = try StrictJSON.canonicalObject(body("{\"b\":2,\"a\":1}"))
    let second = try StrictJSON.canonicalObject(body("{\"a\":1,\"b\":2}"))
    #expect(first == second)
    #expect(OperationService.requestDigest(
        scope: "POST /test", canonicalRequest: first,
        semanticHeaders: ["if-match": "\"one\""]) != OperationService.requestDigest(
            scope: "POST /test", canonicalRequest: first,
            semanticHeaders: ["if-match": "\"two\""]))
}

@Test func signedCursorRoundTripsAndRejectsTampering() throws {
    let codec = CursorCodec(keyData: Data(repeating: 7, count: 32))
    let cursor = PageCursor(lastID: "item-20", limit: 25)
    let encoded = try codec.encode(cursor)
    #expect(try codec.decode(encoded) == cursor)
    var tampered = Array(encoded.utf8)
    tampered[tampered.count / 2] = tampered[tampered.count / 2] == 65 ? 66 : 65
    #expect(throws: CursorError.invalid) {
        try codec.decode(String(decoding: tampered, as: UTF8.self))
    }
}

@Test func routerEnforcesBodyAndHeaderPolicies() async throws {
    let ok: APIRoute.Handler = { _ in APIResponse(status: 200) }
    let router = APIRouter(routes: [
        APIRoute(
            method: "POST", pathPattern: "/v1/lifecycle",
            bodyPolicy: .json(allowedTopLevelKeys: []),
            ifMatchPolicy: .optional, allowsIdempotencyKey: true, handler: ok),
        APIRoute(
            method: "PUT", pathPattern: "/v1/replacement",
            bodyPolicy: .json(allowedTopLevelKeys: []),
            ifMatchPolicy: .required, handler: ok),
    ])
    let headers = ["content-type": "application/json"]
    #expect(await router.route(APIRequest(
        method: "POST", path: "/v1/lifecycle", headers: headers,
        body: body("{}"))).status == 200)
    let missing = await router.route(APIRequest(
        method: "PUT", path: "/v1/replacement", headers: headers, body: body("{}")))
    #expect(missing.status == 412)
    #expect(try errorCode(missing) == "STALE_GENERATION")
    let invalid = await router.route(APIRequest(
        method: "POST", path: "/v1/lifecycle",
        headers: ["content-type": "application/json", "if-match": "unquoted"],
        body: body("{}")))
    #expect(invalid.status == 400)
    let unknown = await router.route(APIRequest(
        method: "POST", path: "/v1/lifecycle", headers: headers,
        body: body("{\"unknown\":true}")))
    #expect(unknown.status == 400)
}

@Test func localServerRejectsSecondStartWithoutRemovingSocket() throws {
    let root = URL(fileURLWithPath: "/tmp/kc02-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let socket = root.appendingPathComponent("runtime/koala.sock")
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: []))
    try server.start()
    #expect(FileManager.default.fileExists(atPath: socket.path))
    let competing = LocalAPIServer(socketURL: socket, router: APIRouter(routes: []))
    #expect(throws: (any Error).self) { try competing.start() }
    #expect(FileManager.default.fileExists(atPath: socket.path))
    #expect(throws: (any Error).self) { try server.start() }
    #expect(FileManager.default.fileExists(atPath: socket.path))
    server.stop()
    #expect(!FileManager.default.fileExists(atPath: socket.path))
}

@Test func durableOperationsReplayCancelAndExpireKeys() async throws {
    let root = try temporaryRoot("operations")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    let service = OperationService(store: store)
    let canonical = try StrictJSON.canonicalObject(body("{\"value\":\"one\"}"))
    let request = APIRequest(
        method: "POST", path: "/test", headers: ["idempotency-key": "retry-key"],
        body: canonical)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-10-02T00:00:00Z"))
    let first = try await service.accept(
        kind: "test", scope: "POST /test", request: request,
        resourceID: "resource-1", operationID: "operation-1",
        now: start)
    #expect(!first.replayed)
    #expect(first.operationId == "operation-1")
    let replay = try await service.accept(
        kind: "test", scope: "POST /test", request: request,
        resourceID: "resource-1", operationID: "ignored",
        now: start)
    #expect(replay.replayed)
    #expect(replay.operationId == first.operationId)
    await #expect(throws: StateStoreError.idempotencyConflict) {
        _ = try await service.acceptCanonical(
            kind: "test", scope: "POST /test", idempotencyKey: "retry-key",
            canonicalRequest: body("{\"value\":\"different\"}"), operationID: "conflict",
            now: start)
    }

    let cancellation = try await service.cancel(id: first.operationId)
    #expect(cancellation.cancellationAccepted)
    #expect(cancellation.operation.cancelRequested)
    #expect(cancellation.operation.result == .object(["resourceId": .string("resource-1")]))
    try await service.complete(
        id: first.operationId, state: .succeeded, checkpoint: "committed", now: start)
    let terminalCancellation = try await service.cancel(id: first.operationId)
    #expect(!terminalCancellation.cancellationAccepted)
    #expect(terminalCancellation.operation.checkpoint == "committed")

    _ = try await service.accept(
        kind: "pending", scope: "POST /pending",
        request: APIRequest(
            method: "POST", path: "/pending",
            headers: ["idempotency-key": "pending-key"], body: body("{}")),
        operationID: "pending-operation", now: start)
    #expect(try await service.pruneExpiredKeys(
        now: start.addingTimeInterval(24 * 60 * 60 - 1)) == 0)
    #expect(try await service.pruneExpiredKeys(
        now: start.addingTimeInterval(24 * 60 * 60 + 1)) == 1)
    #expect(try await store.idempotencyKeyCount() == 1)
}

@Test func expiredTerminalKeyStopsMatchingDuringAdmission() async throws {
    let root = try temporaryRoot("automatic-expiry")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    let service = OperationService(store: store)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-10-02T00:00:00Z"))
    let request = body("{}")
    let apiRequest = APIRequest(
        method: "POST", path: "/test", headers: ["idempotency-key": "reusable"],
        body: request)
    let first = try await service.accept(
        kind: "test", scope: "POST /test", request: apiRequest,
        operationID: "first", now: start)
    try await service.complete(
        id: first.operationId, state: .succeeded, checkpoint: "done", now: start)
    let beforeExpiry = try await service.accept(
        kind: "test", scope: "POST /test", request: apiRequest,
        operationID: "too-soon",
        now: start.addingTimeInterval(24 * 60 * 60 - 1))
    #expect(beforeExpiry.replayed)
    #expect(beforeExpiry.operationId == "first")
    let afterExpiry = try await service.accept(
        kind: "test", scope: "POST /test", request: apiRequest,
        operationID: "second",
        now: start.addingTimeInterval(24 * 60 * 60 + 1))
    #expect(!afterExpiry.replayed)
    #expect(afterExpiry.operationId == "second")
    #expect(try await store.idempotencyKeyCount() == 1)
}

@Test func invalidStateMapsToConflictWithoutInternalText() throws {
    let request = APIRequest(method: "DELETE", path: "/v1/vms/x", requestID: "req-1")
    let response = ControlAPI.map(StateStoreError.invalidState("vm x cannot be removed while Running"),
                                  request: request)
    #expect(response.status == 409)
    let body = String(decoding: response.body, as: UTF8.self)
    #expect(body.contains("\"INVALID_STATE\"") && !body.contains("Running"))
    // The shared generation tag keeps the runtime-update encoding.
    #expect(VMGenerationETag.value(vmID: "vm-1", generation: 3).hasPrefix("\"k1."))
}

/// S02A2 (F1): every API JSON body is parsed with a bounded depth.
@Test func strictJSONBoundsNestingDepth() throws {
    func nested(_ depth: Int) -> Data {
        Data(("{\"a\":" + String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth) + "}").utf8)
    }
    _ = try StrictJSON.canonicalObject(nested(60))
    #expect(throws: StrictJSONError.invalid) { _ = try StrictJSON.canonicalObject(nested(70)) }
    // About 4,000 levels crashed the manager before S02A2.
    #expect(throws: StrictJSONError.invalid) { _ = try StrictJSON.canonicalObject(nested(4_096)) }
}

// S02A2B2: a cursor token is a few hundred bytes; longer ones are refused
// before decoding, even when correctly signed.
@Test func cursorTokensHaveABoundedLength() throws {
    let codec = CursorCodec(keyData: Data(repeating: 7, count: 32))
    let longest = PageCursor(lastID: String(repeating: "a", count: CursorCodec.maximumLastIDBytes), limit: 1)
    let token = try codec.encode(longest)
    #expect(token.utf8.count <= CursorCodec.maximumTokenBytes)
    #expect(try codec.decode(token) == longest)
    #expect(throws: CursorError.invalid) {
        try codec.encode(PageCursor(lastID: String(repeating: "a", count: CursorCodec.maximumLastIDBytes + 1), limit: 1))
    }
    #expect(throws: CursorError.invalid) { try codec.decode(String(repeating: "A", count: 2_048)) }
}

// W08D1: `/v1/system` reports audit and log retention; without it, no key.
@Test func systemInformationReportsRetention() throws {
    let encoder = JSONEncoder()
    let with = SystemInformation(serverBuild: "t", maximumActiveConnections: 1,
                                 retention: SystemRetention(auditHours: 2_160, completedLogHours: 24))
    let object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(with)) as? [String: Any])
    let retention = try #require(object["retention"] as? [String: Int])
    #expect(retention == ["auditHours": 2_160, "completedLogHours": 24])
    let without = SystemInformation(serverBuild: "t", maximumActiveConnections: 1)
    let plain = try #require(try JSONSerialization.jsonObject(with: encoder.encode(without)) as? [String: Any])
    #expect(plain["retention"] == nil)
}

// W18: the manager's release comes from the installer's layout.
@Test func managerVersionComesFromTheInstallLayout() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("w18-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("versions/0.1.0-preview.16")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let manager = directory.appendingPathComponent("koala-manager")
    try Data("x".utf8).write(to: manager)
    #expect(ManagerVersion.of(executable: manager.path) == "0.1.0-preview.16")
    // A link (e.g. a launcher's) resolves to the real path first.
    let link = root.appendingPathComponent("koala-manager")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: manager)
    #expect(ManagerVersion.of(executable: link.path) == "0.1.0-preview.16")
    // Anything else is a development build.
    #expect(ManagerVersion.of(executable: link.path + "-missing") == "dev")
    let bad = root.appendingPathComponent("versions/.hidden")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: bad.appendingPathComponent("koala-manager"))
    #expect(ManagerVersion.of(executable: bad.appendingPathComponent("koala-manager").path) == "dev")
    let other = root.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: other.appendingPathComponent("koala-manager"))
    #expect(ManagerVersion.of(executable: other.appendingPathComponent("koala-manager").path) == "dev")
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
        SystemInformation(serverBuild: "t", maximumActiveConnections: 1, version: "0.1.0-preview.16"))) as? [String: Any]
    #expect(encoded?["version"] as? String == "0.1.0-preview.16" && encoded?["serverBuild"] as? String == "t")
}

// C37 (#413): a VM name's latest creates, newest first; only creates for that
// name, and the requested name is kept beside `resourceId` from acceptance.
@Test func recentCreatesFindAVMNamesLatestCreates() async throws {
    let root = try temporaryRoot("recent-creates")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    let service = OperationService(store: store)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-11-07T00:00:00Z"))
    func create(_ id: String, name: String, kind: String = "vm.create", at seconds: TimeInterval) async throws {
        _ = try await service.accept(
            kind: kind, scope: "POST /v1/vms", request: APIRequest(method: "POST", path: "/v1/vms", body: body("{}")),
            resourceID: "vm-\(id)", resultFields: ["name": name], operationID: id,
            now: start.addingTimeInterval(seconds))
    }
    try await create("op-1", name: "dev", at: 0)
    try await create("op-2", name: "other", at: 1)
    try await create("op-3", name: "dev", at: 2)
    try await create("op-4", name: "dev", kind: "vm.start", at: 3)
    try await service.complete(
        id: "op-3", state: .failed, checkpoint: "vm-create-failed",
        resultJSON: Data(#"{"name":"dev","reason":"no room","vmId":"vm-op-3"}"#.utf8),
        errorCode: "RESOURCE_EXHAUSTED", now: start.addingTimeInterval(4))

    let found = try await service.recentCreates(name: "dev")
    #expect(found.map(\.operationId) == ["op-3", "op-1"])
    #expect(found[0].state == "failed" && found[0].errorCode == "RESOURCE_EXHAUSTED")
    #expect(found[1].result == .object(["name": .string("dev"), "resourceId": .string("vm-op-1")]))
    #expect(try await service.recentCreates(name: "nobody").isEmpty)
    #expect(try await service.recentCreates(name: "other").map(\.operationId) == ["op-2"])
}
