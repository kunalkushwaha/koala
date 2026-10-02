import Foundation
import KoalaAPI
import KoalaCore

public enum VolumeRoutes {
    private struct CreateRequest: Decodable {
        let name: String
        let sizeMiB: Int64
    }

    public static func make(
        storage: DiskStorageService, operations: OperationService
    ) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/volumes",
                bodyPolicy: .json(allowedTopLevelKeys: ["name", "sizeMiB"]),
                allowsIdempotencyKey: true
            ) { request in
                do {
                    let body = try JSONDecoder().decode(CreateRequest.self, from: request.body)
                    let proposed = UUID().uuidString.lowercased()
                    let receipt = try await operations.accept(
                        kind: "volume.create", scope: "POST /v1/volumes", request: request,
                        resourceID: proposed)
                    guard let volumeID = receipt.resourceId else {
                        return .failure(
                            status: 500, code: "INTERNAL", message: "The volume ID is unavailable.",
                            retryable: false, requestID: request.requestID)
                    }
                    if !receipt.replayed {
                        Task {
                            do {
                                let result = try await storage.createVolume(
                                    id: volumeID, name: body.name,
                                    capacityBytes: try bytes(body.sizeMiB),
                                    operationID: receipt.operationId)
                                try await operations.complete(
                                    id: receipt.operationId, state: .succeeded,
                                    checkpoint: StorageCheckpoint.ready.rawValue,
                                    resultJSON: try JSONEncoder.sorted.encode(result))
                            } catch {
                                try? await operations.complete(
                                    id: receipt.operationId, state: .failed,
                                    checkpoint: "volume-create-failed", errorCode: errorCode(error))
                            }
                        }
                    }
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/volumes") { request in
                do {
                    return .json(
                        status: 200, try await storage.volumesView(),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "DELETE", pathPattern: "/v1/volumes/{id}",
                bodyPolicy: .none, allowsIdempotencyKey: true
            ) { request in
                guard let id = request.pathParameters["id"] else {
                    return .failure(
                        status: 400, code: "INVALID_ARGUMENT", message: "The volume ID is missing.",
                        retryable: false, requestID: request.requestID)
                }
                do {
                    let receipt = try await operations.accept(
                        kind: "volume.delete", scope: "DELETE /v1/volumes/\(id)",
                        request: request, resourceID: id)
                    if !receipt.replayed {
                        Task {
                            do {
                                try await storage.deleteVolume(id: id, operationID: receipt.operationId)
                                try await operations.complete(
                                    id: receipt.operationId, state: .succeeded,
                                    checkpoint: StorageCheckpoint.deleted.rawValue)
                            } catch {
                                try? await operations.complete(
                                    id: receipt.operationId, state: .failed,
                                    checkpoint: "volume-delete-failed", errorCode: errorCode(error))
                            }
                        }
                    }
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
        ]
    }

    public static func errorCode(_ error: Error) -> String {
        switch error {
        case StorageError.hostSpaceExhausted: "RESOURCE_EXHAUSTED"
        case StorageError.diskBusy, StateStoreError.constraint: "CONFLICT"
        case StorageError.invalidCapacity, StorageError.invalidIdentifier, StorageError.invalidName:
            "INVALID_ARGUMENT"
        case StateStoreError.notFound: "NOT_FOUND"
        case StorageError.identityMismatch, StorageError.unsafePath: "STORAGE_IDENTITY_MISMATCH"
        default: "INTERNAL"
        }
    }

    private static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        let code = errorCode(error)
        let status: Int
        switch code {
        case "INVALID_ARGUMENT": status = 400
        case "NOT_FOUND": status = 404
        case "CONFLICT", "STORAGE_IDENTITY_MISMATCH": status = 409
        case "RESOURCE_EXHAUSTED": status = 429
        default: status = 500
        }
        return .failure(
            status: status, code: code, message: "The volume operation could not be completed.",
            retryable: code == "RESOURCE_EXHAUSTED", requestID: request.requestID)
    }

    private static func bytes(_ sizeMiB: Int64) throws -> Int64 {
        let (value, overflow) = sizeMiB.multipliedReportingOverflow(by: 1024 * 1024)
        guard !overflow else { throw StorageError.invalidCapacity }
        return value
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let value = JSONEncoder(); value.outputFormatting = [.sortedKeys]
        return value
    }
}
