import Crypto
import Foundation
import KoalaCore

public struct OperationView: Codable, Equatable, Sendable {
    public let operationId: String
    public let state: String
    public let kind: String
    public let checkpoint: String
    public let cancelRequested: Bool
    public let result: JSONValue?
    public let errorCode: String?
    public let completedAt: String?
}

public struct OperationReceipt: Codable, Equatable, Sendable {
    public let operationId: String
    public let state: String
    public let kind: String
    public let resourceId: String?
    public let replayed: Bool

    public init(
        operationId: String, state: String, kind: String,
        resourceId: String?, replayed: Bool
    ) {
        self.operationId = operationId
        self.state = state
        self.kind = kind
        self.resourceId = resourceId
        self.replayed = replayed
    }
}

public struct CancellationReceipt: Codable, Equatable, Sendable {
    public let operation: OperationView
    public let cancellationAccepted: Bool
}

public protocol OperationCancellationObserving: Sendable {
    func operationCancellationRequested(id: String) async
}

public actor OperationService {
    public static let idempotencyRetentionSeconds: TimeInterval = 24 * 60 * 60

    private let store: StateStore
    private let cancellationObserver: (any OperationCancellationObserving)?

    public init(
        store: StateStore,
        cancellationObserver: (any OperationCancellationObserving)? = nil
    ) {
        self.store = store
        self.cancellationObserver = cancellationObserver
    }

    /// C37: `resultFields` go into the accepted operation's result beside
    /// `resourceId` (a create's requested `name`).
    public func accept(
        kind: String, scope: String, request: APIRequest,
        resourceID: String? = nil, resultFields: [String: String] = [:],
        vmID: String? = nil, runID: String? = nil,
        operationID: String = UUID().uuidString.lowercased(), now: Date = Date()
    ) async throws -> OperationReceipt {
        try await acceptCanonical(
            kind: kind, scope: scope,
            idempotencyKey: request.headers["idempotency-key"],
            canonicalRequest: request.body,
            semanticHeaders: request.headers["if-match"].map { ["if-match": $0] } ?? [:],
            resourceID: resourceID, resultFields: resultFields, vmID: vmID, runID: runID,
            operationID: operationID, now: now)
    }

    func acceptCanonical(
        kind: String, scope: String, idempotencyKey: String?, canonicalRequest: Data,
        semanticHeaders: [String: String] = [:], resourceID: String? = nil,
        resultFields: [String: String] = [:], vmID: String? = nil, runID: String? = nil,
        operationID: String = UUID().uuidString.lowercased(), now: Date = Date()
    ) async throws -> OperationReceipt {
        let requestDigest = Self.requestDigest(
            scope: scope, canonicalRequest: canonicalRequest,
            semanticHeaders: semanticHeaders)
        let resultData: Data?
        if let resourceID {
            resultData = try JSONSerialization.data(
                withJSONObject: resultFields.merging(["resourceId": resourceID]) { _, id in id },
                options: [.sortedKeys])
        } else {
            resultData = nil
        }
        let keyed = idempotencyKey != nil
        let accepted = try await store.acceptOperation(OperationAcceptance(
            id: operationID, vmID: vmID, runID: runID, kind: kind,
            createdAt: Self.timestamp(now), resultJSON: resultData,
            idempotencyScope: keyed ? scope : nil,
            idempotencyKey: idempotencyKey,
            requestDigest: keyed ? requestDigest : nil))
        let view = Self.view(accepted.operation)
        let resourceID: String?
        if case .object(let object) = view.result,
           case .string(let value) = object["resourceId"] {
            resourceID = value
        } else {
            resourceID = nil
        }
        return OperationReceipt(
            operationId: view.operationId, state: view.state, kind: view.kind,
            resourceId: resourceID, replayed: accepted.replayed)
    }

    public func operation(id: String) async throws -> OperationView {
        Self.view(try await store.operation(id: id))
    }

    /// C37 (#413): a name's latest creates, newest first.
    public func recentCreates(name: String) async throws -> [OperationView] {
        try await store.recentOperations(kind: "vm.create", resultName: name).map(Self.view)
    }

    public func cancel(id: String) async throws -> CancellationReceipt {
        let result = try await store.requestOperationCancellation(id: id)
        if result.cancellationAccepted {
            await cancellationObserver?.operationCancellationRequested(id: id)
        }
        return CancellationReceipt(
            operation: Self.view(result.operation),
            cancellationAccepted: result.cancellationAccepted)
    }

    public func complete(
        id: String, state: OperationState, checkpoint: String,
        resultJSON: Data? = nil, errorCode: String? = nil, now: Date = Date()
    ) async throws {
        let completedAt = Self.timestamp(now)
        let expiry = Self.timestamp(now.addingTimeInterval(Self.idempotencyRetentionSeconds))
        try await store.advanceOperation(
            id: id, state: state, checkpoint: checkpoint, resultJSON: resultJSON,
            errorCode: errorCode, completedAt: completedAt,
            idempotencyExpiresAt: expiry)
    }

    @discardableResult
    public func pruneExpiredKeys(now: Date = Date()) async throws -> Int32 {
        try await store.pruneExpiredIdempotencyKeys(at: Self.timestamp(now))
    }

    public static func requestDigest(
        scope: String, canonicalRequest: Data,
        semanticHeaders: [String: String] = [:]
    ) -> String {
        var input = Data(scope.utf8)
        input.append(0)
        for (name, value) in semanticHeaders.sorted(by: { $0.key < $1.key }) {
            input.append(contentsOf: name.lowercased().utf8)
            input.append(0x3a)
            input.append(contentsOf: value.utf8)
            input.append(0x0a)
        }
        input.append(0)
        input.append(canonicalRequest)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func view(_ snapshot: OperationSnapshot) -> OperationView {
        OperationView(
            operationId: snapshot.id, state: snapshot.state.rawValue,
            kind: snapshot.kind, checkpoint: snapshot.checkpoint,
            cancelRequested: snapshot.cancelRequested, result: JSONValue.parse(snapshot.resultJSON),
            errorCode: snapshot.errorCode, completedAt: snapshot.completedAt)
    }
}
