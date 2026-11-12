import Foundation
import KoalaAPI

public enum ExecutionRoutes {
    public static func make(service: ExecutionService) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/vms/{id}/executions",
                bodyPolicy: .json(allowedTopLevelKeys: [
                    "runId", "arguments", "environment", "workingDirectory",
                    "user", "terminal", "timeoutSeconds",
                ]), allowsIdempotencyKey: true
            ) { request in
                guard let vmID = request.pathParameters["id"] else {
                    return invalid(request)
                }
                do {
                    let input = try decode(request.body)
                    let receipt = try await service.create(
                        vmID: vmID, input: input,
                        idempotencyKey: request.headers["idempotency-key"])
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "GET", pathPattern: "/v1/executions/{id}"
            ) { request in
                guard let id = request.pathParameters["id"] else {
                    return invalid(request)
                }
                do {
                    return .json(
                        status: 200, try await service.get(id: id),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "POST", pathPattern: "/v1/executions/{id}/cancel",
                bodyPolicy: .json(allowedTopLevelKeys: []),
                allowsIdempotencyKey: true
            ) { request in
                guard let id = request.pathParameters["id"] else {
                    return invalid(request)
                }
                do {
                    let receipt = try await service.cancel(
                        id: id, idempotencyKey: request.headers["idempotency-key"])
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "GET", pathPattern: "/v1/executions/{id}/attach"
            ) { request in
                .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "A valid WebSocket upgrade is required.",
                    retryable: false, requestID: request.requestID)
            },
        ]
    }

    private struct RequestBody: Decodable {
        let runId: String
        let arguments: [String]
        let environment: [String: String]?
        let workingDirectory: String?
        let user: String?
        let terminal: Bool?
        let timeoutSeconds: Int?
    }

    // Internal, not private, for S02A1's fuzz target.
    static func decode(_ data: Data) throws -> AdditionalExecutionInput {
        let value: RequestBody
        do { value = try JSONDecoder().decode(RequestBody.self, from: data) }
        catch { throw ExecutionServiceError.invalidArgument }
        guard !value.runId.isEmpty, value.runId.utf8.count <= 128,
              !value.arguments.isEmpty,
              value.timeoutSeconds.map({ (1...604_800).contains($0) }) ?? true else {
            throw ExecutionServiceError.invalidArgument
        }
        return AdditionalExecutionInput(
            runID: value.runId, arguments: value.arguments,
            environment: value.environment ?? [:],
            workingDirectory: value.workingDirectory, user: value.user,
            terminal: value.terminal ?? false,
            timeoutSeconds: value.timeoutSeconds)
    }

    private static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        let typed = error as? ExecutionServiceError ?? .resourceExhausted
        let status: Int
        let code: String
        let message: String
        let retryable: Bool
        switch typed {
        case .invalidArgument:
            (status, code, message, retryable) = (
                400, "INVALID_ARGUMENT", "The execution request is invalid.", false)
        case .invalidRequest(let reason):
            (status, code, message, retryable) = (
                400, "INVALID_ARGUMENT", "The execution request is invalid: \(reason).", false)
        case .notFound:
            (status, code, message, retryable) = (
                404, "NOT_FOUND", "The requested execution was not found.", false)
        case .invalidState:
            (status, code, message, retryable) = (
                409, "INVALID_STATE", "The VM state does not allow this execution.", false)
        case .conflict:
            (status, code, message, retryable) = (
                409, "CONFLICT", "Another VM operation is in progress.", true)
        case .guestUnavailable:
            (status, code, message, retryable) = (
                409, "GUEST_UNAVAILABLE", "The guest control channel is unavailable.", true)
        case .journalUnreadable:
            // C46 (#451): retrying can't help; only a new run of the VM does.
            (status, code, message, retryable) = (
                409, "GUEST_UNAVAILABLE",
                "The VM's run journal can't be read, so no execution can be recorded; "
                    + "nothing was run. Stop and start the VM.", false)
        case .startFailed:
            (status, code, message, retryable) = (
                409, "EXEC_START_FAILED", "The guest rejected process creation.", false)
        case .idempotencyConflict:
            (status, code, message, retryable) = (
                409, "IDEMPOTENCY_CONFLICT", "The idempotency key belongs to another request.", false)
        case .resourceExhausted:
            (status, code, message, retryable) = (
                429, "RESOURCE_EXHAUSTED", "The request could not make durable progress.", true)
        }
        return .failure(
            status: status, code: code, message: message,
            retryable: retryable, requestID: request.requestID)
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "The execution request is invalid.", retryable: false,
            requestID: request.requestID)
    }
}
