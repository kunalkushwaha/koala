import Foundation
import KoalaAPI
import KoalaCore
@_exported import KoalaTransferHost

/// `FileTransferView` as published by the API contract.
public struct FileTransferView: Codable, Equatable, Sendable {
    public let transferId: String
    public let operationId: String
    public let vmId: String
    public let runId: String
    public let direction: String
    public let guestPath: String
    public let state: String
    public let acknowledgedBytes: Int64
    public let acknowledgedEntries: Int64
    public let manifestDigest: String?
    public let errorCode: String?
    public let createdAt: String
    public let finishedAt: String?

    public init(_ record: FileTransferRecord) {
        transferId = record.id; operationId = record.operationID; vmId = record.vmID
        runId = record.runID; direction = record.direction.rawValue
        guestPath = record.guestPath; state = record.state.rawValue
        acknowledgedBytes = record.acknowledgedBytes
        acknowledgedEntries = record.acknowledgedEntries
        manifestDigest = record.manifestDigest; errorCode = record.errorCode
        createdAt = record.createdAt; finishedAt = record.finishedAt
    }

    // Optional fields are published as explicit nulls, as the contract requires.
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(transferId, forKey: .transferId)
        try values.encode(operationId, forKey: .operationId)
        try values.encode(vmId, forKey: .vmId)
        try values.encode(runId, forKey: .runId)
        try values.encode(direction, forKey: .direction)
        try values.encode(guestPath, forKey: .guestPath)
        try values.encode(state, forKey: .state)
        try values.encode(acknowledgedBytes, forKey: .acknowledgedBytes)
        try values.encode(acknowledgedEntries, forKey: .acknowledgedEntries)
        try values.encode(manifestDigest, forKey: .manifestDigest)
        try values.encode(errorCode, forKey: .errorCode)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(finishedAt, forKey: .finishedAt)
    }
}

public enum FileTransferRoutes {
    public static func routes(service: FileTransferService) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/vms/{id}/file-transfers",
                bodyPolicy: .json(allowedTopLevelKeys: [
                    "runId", "direction", "guestPath", "limits", "replacement",
                ]),
                allowsIdempotencyKey: true
            ) { request in
                guard let vmID = request.pathParameters["id"] else {
                    return failure(400, "INVALID_ARGUMENT", request)
                }
                do {
                    let accepted = try await service.create(
                        vmID: vmID, body: request.body,
                        idempotencyKey: request.headers["idempotency-key"])
                    return .json(
                        status: 202, FileTransferView(accepted.transfer),
                        headers: [
                            "Location": "/v1/file-transfers/\(accepted.transfer.id)",
                            "X-Request-ID": request.requestID,
                        ])
                } catch {
                    return map(error, request)
                }
            },
            APIRoute(method: "GET", pathPattern: "/v1/file-transfers/{id}") { request in
                guard let id = request.pathParameters["id"] else {
                    return failure(400, "INVALID_ARGUMENT", request)
                }
                do {
                    return .json(status: 200, FileTransferView(try await service.status(id: id)),
                                 headers: ["X-Request-ID": request.requestID])
                } catch {
                    return map(error, request)
                }
            },
            APIRoute(method: "POST", pathPattern: "/v1/file-transfers/{id}/cancel") { request in
                guard let id = request.pathParameters["id"] else {
                    return failure(400, "INVALID_ARGUMENT", request)
                }
                do {
                    return .json(status: 202, FileTransferView(try await service.cancel(id: id)),
                                 headers: ["X-Request-ID": request.requestID])
                } catch {
                    return map(error, request)
                }
            },
        ]
    }

    static func failure(_ status: Int, _ code: String, _ request: APIRequest) -> APIResponse {
        .failure(status: status, code: code, message: "The file transfer request failed.",
                 retryable: false, requestID: request.requestID)
    }

    static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        switch error {
        case FileTransferServiceError.invalidRequest:
            return failure(400, "INVALID_ARGUMENT", request)
        case FileTransferServiceError.staleRun:
            return failure(409, "STALE_RUN", request)
        case FileTransferServiceError.expired:
            return failure(410, "TRANSFER_EXPIRED", request)
        case FileTransferServiceError.terminal:
            return failure(409, "TRANSFER_TERMINAL", request)
        case FileTransferServiceError.wrongDirection:
            return failure(409, "TRANSFER_DIRECTION", request)
        case FileTransferServiceError.channelLost:
            return failure(409, "TRANSFER_CHANNEL_LOST", request)
        case FileTransferServiceError.busy:
            return .failure(status: 429, code: "TRANSFER_BUSY",
                            message: "No transfer capacity is available; retry later.",
                            retryable: true, requestID: request.requestID)
        case let error as TransferError:
            return failure(400, error.code, request)
        default:
            return ControlAPI.map(error, request: request)
        }
    }
}
