// W18: `GET /v1/system/status`: what `koala system info` needs to explain
// a refused VM, computed per request. Read-only: it takes no admission
// permit and stops nothing.
import Foundation
import KoalaAPI
import KoalaLogs
import KoalaResources

enum SystemStatusRoute {
    static func make(
        version: String, admission: ResourceAdmissionController, device: UInt64, mirror: AuditMirror
    ) -> APIRoute {
        APIRoute(method: "GET", pathPattern: "/v1/system/status") { request in
            guard request.query.isEmpty else {
                return .failure(status: 400, code: "INVALID_ARGUMENT", message: "The request is invalid.",
                                retryable: false, requestID: request.requestID)
            }
            return .jsonObject(status: 200, await view(version: version, admission: admission, device: device,
                                                      mirror: mirror),
                               headers: ["X-Request-ID": request.requestID])
        }
    }

    static func view(
        version: String, admission: ResourceAdmissionController, device: UInt64, mirror: AuditMirror
    ) async -> [String: Any] {
        var object: [String: Any] = ["sampledAt": ISO8601DateFormatter().string(from: Date()), "version": version]
        do {
            var capacity = try jsonObject(try await admission.capacity(expectedFilesystemDevice: device))
            capacity["available"] = true
            object["admission"] = capacity
        } catch {
            object["admission"] = ["available": false, "reason": "the host could not be measured (\(error))"]
        }
        object["auditCopy"] = (try? await mirror.status()).flatMap { try? jsonObject($0) } ?? NSNull()
        return object
    }

    static func jsonObject(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}
