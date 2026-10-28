import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore

/// `POST/GET /v1/vms`, `GET/DELETE /v1/vms/{id}` and `PUT /v1/vms/{id}/spec`
/// (openapi.json; W07B1).
public enum VMRoutes {
    public static func make(
        service: VMDefinitionService, lifecycle: VMLifecycleService? = nil
    ) -> [APIRoute] {
        var routes = definitionRoutes(service: service)
        if let lifecycle {
            for action in ["start", "stop"] {
                routes.append(APIRoute(
                    method: "POST", pathPattern: "/v1/vms/{id}/\(action)",
                    bodyPolicy: .json(allowedTopLevelKeys: []),
                    ifMatchPolicy: .optional, allowsIdempotencyKey: true
                ) { request in
                    guard let id = request.pathParameters["id"] else { return invalid(request) }
                    do {
                        let receipt = action == "start"
                            ? try await lifecycle.start(id: id, request: request)
                            : try await lifecycle.stop(id: id, request: request)
                        return accepted(receipt, request)
                    } catch { return map(error, request) }
                })
            }
        }
        return routes
    }

    static func definitionRoutes(service: VMDefinitionService) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/vms",
                bodyPolicy: .json(allowedTopLevelKeys: JobRoutes.allowedSpecKeys),
                allowsIdempotencyKey: true
            ) { request in
                do { return accepted(try await service.create(request), request) }
                catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/vms") { request in
                guard Set(request.query.keys).isSubset(of: ["limit", "cursor"]) else {
                    return invalid(request)
                }
                let limit = request.query["limit"].map { Int($0) }
                if let limit, limit == nil { return invalid(request) }
                do {
                    return .json(
                        status: 200,
                        try await service.list(limit: limit ?? nil, cursor: request.query["cursor"]),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/vms/{id}/stats") { request in
                guard let id = request.pathParameters["id"], request.query.isEmpty else { return invalid(request) }
                do {
                    return APIResponse(
                        status: 200,
                        headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                        body: try await service.stats(id: id))
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/stats") { request in
                guard request.query.isEmpty else { return invalid(request) }
                do {
                    return APIResponse(
                        status: 200,
                        headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                        body: try await service.allStats())
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/vms/{id}") { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do {
                    let detail = try await service.inspect(id: id)
                    return APIResponse(
                        status: 200,
                        headers: ["Content-Type": "application/json", "ETag": detail.etag,
                                  "X-Request-ID": request.requestID],
                        body: try detail.json())
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "PUT", pathPattern: "/v1/vms/{id}/spec",
                bodyPolicy: .json(allowedTopLevelKeys: JobRoutes.allowedSpecKeys),
                ifMatchPolicy: .required, allowsIdempotencyKey: true
            ) { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do {
                    let (receipt, etag) = try await service.replaceSpec(id: id, request: request)
                    var response = accepted(receipt, request)
                    if let etag { response = response.adding(header: "ETag", value: etag) }
                    return response
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "DELETE", pathPattern: "/v1/vms/{id}", ifMatchPolicy: .optional
            ) { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do { return accepted(try await service.remove(id: id, request: request), request) }
                catch { return map(error, request) }
            },
        ]
    }

    static func accepted(_ receipt: OperationReceipt, _ request: APIRequest) -> APIResponse {
        .json(status: 202, receipt, headers: [
            "Location": "/v1/operations/\(receipt.operationId)",
            "X-Request-ID": request.requestID,
        ])
    }

    static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(status: 400, code: "INVALID_ARGUMENT", message: "The request is invalid.",
                 retryable: false, requestID: request.requestID)
    }

    static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        switch error {
        case let error as ConfigurationError:
            return .failure(
                status: 400, code: error.code, message: "The VM specification is invalid.",
                retryable: false, requestID: request.requestID, details: ["pointer": error.pointer])
        case VMDefinitionError.immutableField(let pointer):
            return .failure(
                status: 400, code: "INVALID_SPEC",
                message: "This field cannot change by spec replacement.", retryable: false,
                requestID: request.requestID, details: ["pointer": pointer])
        case VMDefinitionError.preconditionFailed:
            return .failure(
                status: 412, code: "STALE_GENERATION",
                message: "The supplied generation is stale.", retryable: false,
                requestID: request.requestID)
        case VMDefinitionError.nameInUse:
            return .failure(
                status: 409, code: "CONFLICT", message: "A VM with this name already exists.",
                retryable: false, requestID: request.requestID, details: ["pointer": "/name"])
        case is CursorError:
            return invalid(request)
        default:
            return ControlAPI.map(error, request: request)
        }
    }
}

extension APIResponse {
    func adding(header name: String, value: String) -> APIResponse {
        var headers = self.headers
        headers[name] = value
        return APIResponse(status: status, headers: headers, body: body)
    }
}
