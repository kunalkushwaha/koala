import Foundation
import KoalaAPI

public enum NamedSecretRoutes {
    public static func make(service: NamedSecretService) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/secrets/{name}",
                bodyPolicy: .binary(
                    contentType: "application/octet-stream",
                    maximumBytes: NamedSecretService.maximumValueBytes)
            ) { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty,
                      request.headers["content-encoding"] == nil else {
                    return invalid(request)
                }
                var value = request.body
                defer { value.resetBytes(in: value.indices) }
                do {
                    return .json(
                        status: 200, try await service.replace(name: name, value: value),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/secrets/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else {
                    return invalid(request)
                }
                do {
                    return .json(
                        status: 200, try await service.metadata(name: name),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(method: "DELETE", pathPattern: "/v1/secrets/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else {
                    return invalid(request)
                }
                do {
                    _ = try await service.delete(name: name)
                    return APIResponse(
                        status: 204, headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
        ]
    }

    private static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        let status: Int
        let code: String
        let message: String
        switch error {
        case NamedSecretError.invalidName, NamedSecretError.invalidValueSize:
            status = 400; code = "INVALID_ARGUMENT"
            message = "The secret request is invalid."
        case NamedSecretError.notFound:
            status = 404; code = "NOT_FOUND"
            message = "The named secret was not found."
        default:
            status = 500; code = "SECRET_STORE_UNAVAILABLE"
            message = "The secret store is unavailable."
        }
        return .failure(
            status: status, code: code, message: message, retryable: false,
            requestID: request.requestID)
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(
            status: 400, code: "INVALID_ARGUMENT", message: "The secret request is invalid.",
            retryable: false, requestID: request.requestID)
    }
}
