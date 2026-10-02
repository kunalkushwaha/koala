import Darwin
import Foundation
import KoalaAPI
import KoalaCore

private func jsonObject(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw StateStoreError.invalidInput("object required")
    }
    return object
}

private func appendLine(_ line: String, to url: URL) throws {
    if !FileManager.default.fileExists(atPath: url.path) {
        try Data().write(to: url, options: .atomic)
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\(line)\n".utf8))
    try handle.synchronize()
}

private func operationResponse(
    _ receipt: OperationReceipt, request: APIRequest, status: Int = 202
) -> APIResponse {
    .json(
        status: status, receipt,
        headers: ["Location": "/v1/operations/\(receipt.operationId)",
                  "X-Request-ID": request.requestID])
}

private func routes(
    store: StateStore, operations: OperationService, sideEffects: URL,
    crashAfterReceipt: Bool, cursorCodec: CursorCodec
) -> [APIRoute] {
    [
        APIRoute(
            method: "POST", pathPattern: "/v1/test/mutations",
            bodyPolicy: .json(allowedTopLevelKeys: ["value"]),
            ifMatchPolicy: .optional, allowsIdempotencyKey: true
        ) { request in
            do {
                let object = try jsonObject(request.body)
                guard let value = object["value"] as? String else {
                    throw StateStoreError.invalidInput("value")
                }
                let receipt = try await operations.accept(
                    kind: "test.mutation", scope: "POST /v1/test/mutations",
                    request: request, resourceID: value)
                if !receipt.replayed {
                    if crashAfterReceipt { Darwin._exit(86) }
                    try appendLine(receipt.operationId, to: sideEffects)
                }
                return operationResponse(receipt, request: request)
            } catch {
                return ControlAPI.map(error, request: request)
            }
        },
        APIRoute(
            method: "POST", pathPattern: "/v1/test/operations/{id}/complete",
            bodyPolicy: .json(allowedTopLevelKeys: [])
        ) { request in
            guard let id = request.pathParameters["id"] else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT", message: "The request is invalid.",
                    retryable: false, requestID: request.requestID)
            }
            do {
                try await operations.complete(
                    id: id, state: .succeeded, checkpoint: "test-complete")
                return .jsonObject(status: 200, ["operationId": id, "state": "succeeded"])
            } catch {
                return ControlAPI.map(error, request: request)
            }
        },
        APIRoute(
            method: "POST", pathPattern: "/v1/test/prune",
            bodyPolicy: .json(allowedTopLevelKeys: ["at"])
        ) { request in
            do {
                let object = try jsonObject(request.body)
                guard let raw = object["at"] as? String,
                      let date = ISO8601DateFormatter().date(from: raw) else {
                    throw StateStoreError.invalidInput("at")
                }
                let removed = try await operations.pruneExpiredKeys(now: date)
                let remaining = try await store.idempotencyKeyCount()
                return .jsonObject(status: 200, [
                    "removed": Int(removed), "remaining": Int(remaining),
                ])
            } catch {
                return ControlAPI.map(error, request: request)
            }
        },
        APIRoute(
            method: "POST", pathPattern: "/v1/test/lifecycle",
            bodyPolicy: .json(allowedTopLevelKeys: []), ifMatchPolicy: .optional,
            allowsIdempotencyKey: true
        ) { request in etagResponse(request) },
        APIRoute(
            method: "PUT", pathPattern: "/v1/test/replacement",
            bodyPolicy: .json(allowedTopLevelKeys: []), ifMatchPolicy: .required,
            allowsIdempotencyKey: true
        ) { request in etagResponse(request) },
        APIRoute(
            method: "POST", pathPattern: "/v1/test/hold",
            bodyPolicy: .json(allowedTopLevelKeys: ["milliseconds"])
        ) { request in
            do {
                let object = try jsonObject(request.body)
                guard let milliseconds = object["milliseconds"] as? Int,
                      (1...5000).contains(milliseconds) else {
                    throw StateStoreError.invalidInput("milliseconds")
                }
                try await Task.sleep(for: .milliseconds(milliseconds))
                return .jsonObject(status: 200, ["heldMilliseconds": milliseconds])
            } catch {
                return ControlAPI.map(error, request: request)
            }
        },
        APIRoute(method: "GET", pathPattern: "/v1/test/items") { request in
            let items = ["alpha", "bravo", "charlie", "delta", "echo"]
            do {
                let cursor: PageCursor
                if let token = request.query["cursor"] {
                    cursor = try cursorCodec.decode(token)
                } else {
                    let raw = request.query["limit"].flatMap(Int.init) ?? 2
                    guard (1...3).contains(raw) else { throw CursorError.invalid }
                    cursor = PageCursor(lastID: "", limit: raw)
                }
                let start: Int
                if cursor.lastID.isEmpty {
                    start = 0
                } else {
                    guard let current = items.firstIndex(of: cursor.lastID) else {
                        throw CursorError.invalid
                    }
                    start = current + 1
                }
                let page = Array(items.dropFirst(start).prefix(cursor.limit))
                let next: String?
                if start + page.count < items.count, let last = page.last {
                    next = try cursorCodec.encode(PageCursor(lastID: last, limit: cursor.limit))
                } else {
                    next = nil
                }
                var object: [String: Any] = ["items": page]
                object["nextCursor"] = next ?? NSNull()
                return .jsonObject(status: 200, object)
            } catch {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The pagination cursor is invalid.", retryable: false,
                    requestID: request.requestID)
            }
        },
    ]
}

private func etagResponse(_ request: APIRequest) -> APIResponse {
    if let supplied = request.headers["if-match"], supplied != "\"generation-1\"" {
        return .failure(
            status: 412, code: "STALE_GENERATION", message: "The supplied generation is stale.",
            retryable: false, requestID: request.requestID)
    }
    return .jsonObject(status: 200, [
        "ifMatch": request.headers["if-match"] ?? NSNull(), "accepted": true,
    ])
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count >= 6, arguments[0] == "serve",
                  let expectedUID = uid_t(arguments[3]),
                  let maximumConnections = Int(arguments[4]) else {
                throw StateStoreError.invalidInput(
                    "usage: serve STATE_ROOT SOCKET EXPECTED_UID MAX_CONNECTIONS READY [--crash-after-receipt]")
            }
            let stateRoot = URL(fileURLWithPath: arguments[1])
            let socket = URL(fileURLWithPath: arguments[2])
            let ready = URL(fileURLWithPath: arguments[5])
            let crash = arguments.dropFirst(6).contains("--crash-after-receipt")
            let store = try StateStore(root: stateRoot, managerID: "api-fixture")
            let operations = OperationService(store: store)
            let cursor = CursorCodec()
            let api = ControlAPI(
                operations: operations,
                system: SystemInformation(
                    serverBuild: "c02-fixture", maximumActiveConnections: maximumConnections),
                additionalRoutes: routes(
                    store: store, operations: operations,
                    sideEffects: stateRoot.appendingPathComponent("side-effects.log"),
                    crashAfterReceipt: crash, cursorCodec: cursor))
            let server = LocalAPIServer(
                socketURL: socket, expectedUID: expectedUID,
                maximumActiveConnections: maximumConnections, router: api.router)
            try server.start()
            try Data("ready\n".utf8).write(to: ready, options: .atomic)
            while true { try await Task.sleep(for: .seconds(60)) }
        } catch {
            FileHandle.standardError.write(Data("koala-api-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
