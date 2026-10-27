import Foundation
import KoalaSystem
import KoalaCore

public struct SystemCapabilities: Encodable, Equatable, Sendable {
    public let snapshots = false
    public let cloning = false
    public let gpuDelegation = false
    public let peerVMGrants = false
    public let livePolicyReplacement = false

    public init() {}
}

/// W08D1: how long audit rows and completed runs' log segments are kept.
public struct SystemRetention: Encodable, Equatable, Sendable {
    public let auditHours: Int
    public let completedLogHours: Int

    public init(auditHours: Int, completedLogHours: Int) {
        self.auditHours = auditHours
        self.completedLogHours = completedLogHours
    }
}

public struct SystemBudgets: Encodable, Equatable, Sendable {
    public let maximumControlBodyBytes: Int
    public let maximumHeaderBytes: Int
    public let maximumActiveConnections: Int
}

public struct SystemInformation: Encodable, Equatable, Sendable {
    public let apiVersion: String
    public let serverBuild: String
    public let architecture: String
    public let minimumMacOS: String
    public let runtimeBundleVersions: [String: String]
    public let admission: SystemAdmissionSummary
    public let capabilities: SystemCapabilities
    public let budgets: SystemBudgets
    public let retention: SystemRetention?

    public init(
        serverBuild: String, architecture: String = HostPlatform.hostArchitecture, minimumMacOS: String = "26.0",
        maximumActiveConnections: Int,
        runtimeBundleVersions: [String: String] = [:],
        admission: SystemAdmissionSummary = SystemAdmissionSummary(
            acceptingNewVMs: false, pressure: "unavailable"),
        retention: SystemRetention? = nil
    ) {
        self.apiVersion = "v1"
        self.serverBuild = serverBuild
        self.architecture = architecture
        self.minimumMacOS = minimumMacOS
        self.runtimeBundleVersions = runtimeBundleVersions
        self.admission = admission
        self.retention = retention
        self.capabilities = SystemCapabilities()
        self.budgets = SystemBudgets(
            maximumControlBodyBytes: LocalAPIServer.maximumControlBodyBytes,
            maximumHeaderBytes: LocalAPIServer.maximumHeaderBytes,
            maximumActiveConnections: maximumActiveConnections)
    }
}

public struct SystemAdmissionSummary: Encodable, Equatable, Sendable {
    public let acceptingNewVMs: Bool
    public let pressure: String

    public init(acceptingNewVMs: Bool, pressure: String) {
        self.acceptingNewVMs = acceptingNewVMs
        self.pressure = pressure
    }
}

public struct ControlAPI: Sendable {
    public let router: APIRouter

    public init(
        operations: OperationService, system: SystemInformation,
        additionalRoutes: [APIRoute] = []
    ) {
        var routes: [APIRoute] = [
            APIRoute(method: "GET", pathPattern: "/v1/system") { request in
                .json(status: 200, system, headers: ["X-Request-ID": request.requestID])
            },
            APIRoute(method: "GET", pathPattern: "/v1/operations/{id}") { request in
                guard let id = request.pathParameters["id"] else {
                    return Self.invalid(request)
                }
                do {
                    return .json(
                        status: 200, try await operations.operation(id: id),
                        headers: ["X-Request-ID": request.requestID])
                } catch {
                    return Self.map(error, request: request)
                }
            },
            APIRoute(
                method: "POST", pathPattern: "/v1/operations/{id}/cancel",
                bodyPolicy: .json(allowedTopLevelKeys: []),
                ifMatchPolicy: .optional, allowsIdempotencyKey: true
            ) { request in
                guard let id = request.pathParameters["id"] else {
                    return Self.invalid(request)
                }
                do {
                    let receipt = try await operations.cancel(id: id)
                    return .json(
                        status: receipt.cancellationAccepted ? 202 : 200, receipt,
                        headers: ["Location": "/v1/operations/\(id)",
                                  "X-Request-ID": request.requestID])
                } catch {
                    return Self.map(error, request: request)
                }
            },
        ]
        routes.append(contentsOf: additionalRoutes)
        self.router = APIRouter(routes: routes)
    }

    public static func map(_ error: Error, request: APIRequest) -> APIResponse {
        switch error {
        case StateStoreError.notFound:
            return .failure(
                status: 404, code: "NOT_FOUND", message: "The requested resource was not found.",
                retryable: false, requestID: request.requestID)
        case StateStoreError.idempotencyConflict:
            return .failure(
                status: 409, code: "IDEMPOTENCY_CONFLICT",
                message: "The idempotency key belongs to a different request.",
                retryable: false, requestID: request.requestID)
        case StateStoreError.databaseFull:
            return .failure(
                status: 429, code: "RESOURCE_EXHAUSTED",
                message: "The local state store has no write capacity.", retryable: true,
                requestID: request.requestID)
        case StateStoreError.busy:
            return .failure(
                status: 429, code: "RESOURCE_EXHAUSTED",
                message: "The local state store is busy.", retryable: true,
                requestID: request.requestID)
        case StateStoreError.generationConflict:
            return .failure(
                status: 412, code: "STALE_GENERATION",
                message: "The supplied generation is stale.", retryable: false,
                requestID: request.requestID)
        case StateStoreError.constraint:
            return .failure(
                status: 409, code: "CONFLICT",
                message: "The request conflicts with existing state.", retryable: false,
                requestID: request.requestID)
        case StateStoreError.invalidState:
            return .failure(
                status: 409, code: "INVALID_STATE",
                message: "The resource's state does not permit this request.",
                retryable: false, requestID: request.requestID)
        case StateStoreError.invalidInput:
            return invalid(request)
        default:
            return .failure(
                status: 500, code: "INTERNAL", message: "The request could not be completed.",
                retryable: false, requestID: request.requestID)
        }
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(
            status: 400, code: "INVALID_ARGUMENT", message: "The request is invalid.",
            retryable: false, requestID: request.requestID)
    }
}
