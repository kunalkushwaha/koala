import Foundation

public enum RouteBodyPolicy: Sendable {
    case none
    case json(allowedTopLevelKeys: Set<String>)
    case binary(contentType: String, maximumBytes: Int)
}

public enum IfMatchPolicy: Sendable {
    case none
    case optional
    case required
}

public struct APIRoute: Sendable {
    public typealias Handler = @Sendable (APIRequest) async -> APIResponse

    public let method: String
    public let pathPattern: String
    public let bodyPolicy: RouteBodyPolicy
    public let ifMatchPolicy: IfMatchPolicy
    public let allowsIdempotencyKey: Bool
    public let handler: Handler

    public init(
        method: String, pathPattern: String, bodyPolicy: RouteBodyPolicy = .none,
        ifMatchPolicy: IfMatchPolicy = .none, allowsIdempotencyKey: Bool = false,
        handler: @escaping Handler
    ) {
        self.method = method
        self.pathPattern = pathPattern
        self.bodyPolicy = bodyPolicy
        self.ifMatchPolicy = ifMatchPolicy
        self.allowsIdempotencyKey = allowsIdempotencyKey
        self.handler = handler
    }
}

public struct APIRouter: Sendable {
    private let routes: [APIRoute]

    public init(routes: [APIRoute]) { self.routes = routes }

    public func route(_ input: APIRequest) async -> APIResponse {
        guard let (route, parameters) = matchedRoute(method: input.method, path: input.path) else {
            return .failure(
                status: 404, code: "NOT_FOUND", message: "The requested endpoint does not exist.",
                retryable: false, requestID: input.requestID)
        }
        var request = input.replacing(pathParameters: parameters)
        if let response = validateHeaders(route: route, request: request) { return response }
        switch route.bodyPolicy {
        case .none:
            guard request.body.isEmpty else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "This endpoint does not accept a request body.", retryable: false,
                    requestID: request.requestID)
            }
        case .json(let allowed):
            guard request.headers["content-type"]?.lowercased()
                .split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
                == "application/json" else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "Content-Type must be application/json.", retryable: false,
                    requestID: request.requestID)
            }
            do {
                request = request.replacing(
                    body: try StrictJSON.canonicalObject(
                        request.body, allowedTopLevelKeys: allowed))
            } catch StrictJSONError.duplicateKey {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "JSON object keys must be unique.", retryable: false,
                    requestID: request.requestID)
            } catch StrictJSONError.unknownField {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The request contains an unknown field.", retryable: false,
                    requestID: request.requestID)
            } catch {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The request body must be a valid JSON object.", retryable: false,
                    requestID: request.requestID)
            }
        case .binary(let contentType, let maximumBytes):
            guard request.headers["content-type"]?.lowercased()
                .split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
                == contentType.lowercased() else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The binary request Content-Type is invalid.", retryable: false,
                    requestID: request.requestID)
            }
            guard !request.body.isEmpty, request.body.count <= maximumBytes else {
                return .failure(
                    status: 413, code: "PAYLOAD_TOO_LARGE",
                    message: "The binary request exceeds its endpoint limit.", retryable: false,
                    requestID: request.requestID)
            }
        }
        return await route.handler(request)
    }

    private func validateHeaders(route: APIRoute, request: APIRequest) -> APIResponse? {
        if let key = request.headers["idempotency-key"] {
            guard route.allowsIdempotencyKey else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "Idempotency-Key is not accepted by this endpoint.", retryable: false,
                    requestID: request.requestID)
            }
            guard !key.isEmpty, key.utf8.count <= 255 else {
                return .failure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "Idempotency-Key must contain 1 to 255 bytes.", retryable: false,
                    requestID: request.requestID)
            }
        }
        let ifMatch = request.headers["if-match"]
        switch route.ifMatchPolicy {
        case .none: break
        case .optional:
            if let ifMatch, !validETag(ifMatch) {
                return invalidETag(requestID: request.requestID)
            }
        case .required:
            guard let ifMatch, validETag(ifMatch) else {
                return .failure(
                    status: 412, code: "STALE_GENERATION",
                    message: "A current If-Match generation is required.", retryable: false,
                    requestID: request.requestID)
            }
        }
        return nil
    }

    private func invalidETag(requestID: String) -> APIResponse {
        .failure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "If-Match must contain one quoted entity tag.", retryable: false,
            requestID: requestID)
    }

    private func validETag(_ value: String) -> Bool {
        value.count >= 2 && value.first == "\"" && value.last == "\""
            && !value.dropFirst().dropLast().contains("\"")
            && !value.contains("\r") && !value.contains("\n")
    }

    private func matchedRoute(
        method: String, path: String
    ) -> (APIRoute, [String: String])? {
        let pathSegments = segments(path)
        for route in routes where route.method == method {
            let pattern = segments(route.pathPattern)
            guard pattern.count == pathSegments.count else { continue }
            var parameters: [String: String] = [:]
            var matched = true
            for (expected, actual) in zip(pattern, pathSegments) {
                if expected.first == "{", expected.last == "}" {
                    let name = String(expected.dropFirst().dropLast())
                    guard !actual.isEmpty else { matched = false; break }
                    parameters[name] = String(actual)
                } else if expected != actual {
                    matched = false
                    break
                }
            }
            if matched { return (route, parameters) }
        }
        return nil
    }

    private func segments(_ path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true)
    }
}
