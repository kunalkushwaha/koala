import Foundation
import KoalaAPI
import KoalaNetwork

/// B01A2b: host-side broker credentials. The value passes through the manager
/// to koala-broker, which writes its own Keychain item (an item another
/// program created would need the keychain password before the broker could
/// read it). The manager never stores or logs it.
enum BrokerRoutes {
    static let maximumValueBytes = 4096

    static func make(broker: BrokerSupervisor?) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/broker/credentials/{name}",
                bodyPolicy: .binary(contentType: "application/octet-stream", maximumBytes: maximumValueBytes)
            ) { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty,
                      request.headers["content-encoding"] == nil else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                var value = request.body
                defer { value.resetBytes(in: value.indices) }
                var encoded = value.base64EncodedString()
                defer { encoded = "" }
                do {
                    let reply = try await call(broker, ["op": "credential-set", "name": name, "value": encoded])
                    return outcome(reply, request) {
                        .json(status: 200, CredentialView(name: name, exists: true,
                                                          policies: reply["policies"] as? [String] ?? [],
                                                          errors: reply["errors"] as? [String] ?? []),
                              headers: ["X-Request-ID": request.requestID])
                    }
                } catch { return unavailable(request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/credentials/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                do {
                    let reply = try await call(broker, ["op": "credential-exists", "name": name])
                    return outcome(reply, request) {
                        reply["exists"] as? Bool == true
                            ? .json(status: 200, CredentialView(name: name, exists: true, policies: nil, errors: nil),
                                    headers: ["X-Request-ID": request.requestID])
                            : notFound(request)
                    }
                } catch { return unavailable(request) }
            },
            APIRoute(method: "DELETE", pathPattern: "/v1/broker/credentials/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                do {
                    let reply = try await call(broker, ["op": "credential-delete", "name": name])
                    return outcome(reply, request) {
                        reply["deleted"] as? Bool == true
                            ? APIResponse(status: 204, headers: ["X-Request-ID": request.requestID])
                            : notFound(request)
                    }
                } catch { return unavailable(request) }
            },
        ]
    }

    private static func call(_ broker: BrokerSupervisor, _ message: [String: Any]) async throws -> [String: Any] {
        let reply = try await broker.passthrough(json: try JSONSerialization.data(withJSONObject: message))
        return try JSONSerialization.jsonObject(with: reply) as? [String: Any] ?? [:]
    }

    struct CredentialView: Encodable {
        let name: String
        let exists: Bool
        let policies: [String]?
        let errors: [String]?
    }

    private static func outcome(_ reply: [String: Any], _ request: APIRequest,
                                _ success: () -> APIResponse) -> APIResponse {
        if reply["ok"] as? Bool == true { return success() }
        switch reply["code"] as? String {
        case "bad_message", "invalid_value":
            return .failure(status: 400, code: "INVALID_ARGUMENT",
                            message: "A broker credential name is 1-128 of A-Z a-z 0-9 . _ - and its value 8-4096 printable ASCII characters.",
                            retryable: false, requestID: request.requestID)
        default:
            return .failure(status: 500, code: "BROKER_KEYCHAIN_ERROR",
                            message: "koala-broker could not use the Keychain item.",
                            retryable: true, requestID: request.requestID)
        }
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(status: 400, code: "INVALID_ARGUMENT", message: "The broker credential request is invalid.",
                 retryable: false, requestID: request.requestID)
    }

    private static func notFound(_ request: APIRequest) -> APIResponse {
        .failure(status: 404, code: "NOT_FOUND", message: "No such broker credential.",
                 retryable: false, requestID: request.requestID)
    }

    private static func unavailable(_ request: APIRequest) -> APIResponse {
        .failure(status: 503, code: "BROKER_UNAVAILABLE",
                 message: "koala-broker is not configured or could not be started.",
                 retryable: true, requestID: request.requestID)
    }
}
