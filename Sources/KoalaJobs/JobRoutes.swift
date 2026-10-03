import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore

public enum JobRoutes {
    public static let allowedSpecKeys: Set<String> = [
        "name", "mode", "image", "profile", "runtime", "resources", "process",
        "network", "shares", "volumes", "secrets", "labels",
    ]

    public static func routes(service: JobService) -> [APIRoute] {
        [APIRoute(
            method: "POST", pathPattern: "/v1/jobs",
            bodyPolicy: .json(allowedTopLevelKeys: allowedSpecKeys),
            allowsIdempotencyKey: true
        ) { request in
            do {
                let receipt = try await service.submit(request)
                return .json(
                    status: 202, receipt,
                    headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
            } catch let error as ConfigurationError {
                return .failure(
                    status: 400, code: error.code,
                    message: "The job specification is invalid.", retryable: false,
                    requestID: request.requestID, details: ["pointer": error.pointer])
            } catch {
                return ControlAPI.map(error, request: request)
            }
        }]
    }
}
