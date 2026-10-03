import Foundation
import KoalaAPI
import KoalaCore

public enum RuntimeUpdateRoutes {
    public static func make(service: RuntimeUpdateService) -> [APIRoute] {
        [APIRoute(
            method: "POST", pathPattern: "/v1/vms/{id}/runtime-updates",
            bodyPolicy: .json(allowedTopLevelKeys: ["bundleDigest", "rollback"]),
            ifMatchPolicy: .required, allowsIdempotencyKey: true
        ) { request in
            guard let vmID = request.pathParameters["id"],
                  let ifMatch = request.headers["if-match"] else {
                return invalid(request)
            }
            do {
                let input = try decode(request.body)
                let receipt = try await service.accept(
                    vmID: vmID, input: input, ifMatch: ifMatch,
                    idempotencyKey: request.headers["idempotency-key"],
                    canonicalRequest: try canonicalRequest(input))
                Task { try? await service.resume(operationID: receipt.operationId) }
                return .json(status: 202, receipt, headers: [
                    "Location": "/v1/operations/\(receipt.operationId)",
                    "X-Request-ID": request.requestID,
                ])
            } catch { return map(error, request) }
        }]
    }

    private static func decode(_ data: Data) throws -> RuntimeUpdateInput {
        let document = try StrictJSONDocument.parse(data)
        guard case .object(let object) = document.root,
              case .string(let digest) = object["bundleDigest"] else {
            throw RuntimeUpdateError.invalidRequest
        }
        let rollback: Bool
        if let value = object["rollback"] {
            guard case .bool(let flag) = value else {
                throw RuntimeUpdateError.invalidRequest
            }
            rollback = flag
        } else {
            rollback = false
        }
        return RuntimeUpdateInput(bundleDigest: digest, rollback: rollback)
    }

    private static func canonicalRequest(_ input: RuntimeUpdateInput) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "bundleDigest": input.bundleDigest,
            "rollback": input.rollback,
        ], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        let code = RuntimeUpdateService.publicCode(error)
        let status: Int
        switch code {
        case "INVALID_ARGUMENT": status = 400
        case "NOT_FOUND", "RUNTIME_NOT_FOUND": status = 404
        case "STALE_GENERATION": status = 412
        case "INVALID_STATE", "ROLLBACK_NOT_RETAINED", "IDEMPOTENCY_CONFLICT":
            status = 409
        case "RESOURCE_EXHAUSTED": status = 429
        default: status = 500
        }
        return .failure(
            status: status, code: code,
            message: message(code), retryable: code == "RESOURCE_EXHAUSTED",
            requestID: request.requestID)
    }

    private static func message(_ code: String) -> String {
        switch code {
        case "RUNTIME_NOT_FOUND": "The selected runtime is not available."
        case "STALE_GENERATION": "The supplied generation is stale."
        case "INVALID_STATE": "The VM state does not allow a runtime update."
        case "ROLLBACK_NOT_RETAINED": "The requested rollback runtime is not retained."
        case "IDEMPOTENCY_CONFLICT": "The idempotency key belongs to another request."
        case "RESOURCE_EXHAUSTED": "The runtime update could not make durable progress."
        case "NOT_FOUND": "The requested VM was not found."
        case "INVALID_ARGUMENT": "The runtime update request is invalid."
        default: "The runtime update could not be accepted."
        }
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "The runtime update request is invalid.", retryable: false,
            requestID: request.requestID)
    }
}
