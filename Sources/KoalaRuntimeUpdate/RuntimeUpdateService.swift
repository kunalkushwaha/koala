import Foundation
import KoalaAPI
import KoalaCore
import KoalaRuntimeBundle

public actor RuntimeUpdateService {
    private let state: StateStore
    private let bundles: RuntimeBundleStore
    private let capabilities: RuntimeHostCapabilityCatalog
    private var inFlight: Set<String> = []

    public init(
        state: StateStore, bundles: RuntimeBundleStore,
        capabilities: RuntimeHostCapabilityCatalog
    ) {
        self.state = state
        self.bundles = bundles
        self.capabilities = capabilities
    }

    public func accept(
        vmID: String, input: RuntimeUpdateInput, ifMatch: String,
        idempotencyKey: String?, canonicalRequest: Data,
        operationID: String = UUID().uuidString.lowercased(), now: Date = Date()
    ) async throws -> OperationReceipt {
        guard !vmID.isEmpty, Self.validDigest(input.bundleDigest) else {
            throw RuntimeUpdateError.invalidRequest
        }
        let scope = "POST /v1/vms/\(vmID)/runtime-updates"
        let keyed = idempotencyKey != nil
        let timestamp = Self.timestamp(now)
        let requestDigest = OperationService.requestDigest(
            scope: scope, canonicalRequest: canonicalRequest,
            semanticHeaders: ["if-match": ifMatch])
        if let idempotencyKey,
           let replay = try await state.replayRuntimeUpdate(
                scope: scope, key: idempotencyKey,
                requestDigest: requestDigest, at: timestamp) {
            return OperationReceipt(
                operationId: replay.operation.id,
                state: replay.operation.state.rawValue,
                kind: replay.operation.kind, resourceId: replay.vmID,
                replayed: true)
        }
        let current = try await state.currentSpec(vmID: vmID)
        guard ifMatch == RuntimeUpdateETag.value(
            vmID: vmID, generation: current.generation) else {
            throw StateStoreError.generationConflict(
                expected: current.generation, actual: current.generation)
        }
        let accepted = try await state.beginRuntimeUpdate(RuntimeUpdateRequest(
            operationID: operationID, vmID: vmID,
            expectedGeneration: current.generation,
            targetRuntimeDigest: input.bundleDigest, rollback: input.rollback,
            createdAt: timestamp,
            idempotencyScope: keyed ? scope : nil,
            idempotencyKey: idempotencyKey,
            requestDigest: keyed ? requestDigest : nil))
        return OperationReceipt(
            operationId: accepted.operation.id,
            state: accepted.operation.state.rawValue,
            kind: accepted.operation.kind,
            resourceId: accepted.vmID,
            replayed: accepted.replayed)
    }

    @discardableResult
    public func resume(
        operationID: String, now: Date = Date()
    ) async throws -> RuntimeUpdateRecoveryResult {
        if inFlight.contains(operationID) {
            let operation = try await state.operation(id: operationID)
            return Self.recoveryResult(operation)
        }
        inFlight.insert(operationID)
        defer { inFlight.remove(operationID) }

        let operation = try await state.operation(id: operationID)
        if [.succeeded, .failed, .cancelled].contains(operation.state) {
            return Self.recoveryResult(operation)
        }
        let intent = try await state.runtimeUpdateIntent(operationID: operationID)
        try await state.advanceOperation(
            id: operationID, state: .running, checkpoint: "verifying")
        do {
            let current = try bundles.verify(digest: intent.currentRuntimeDigest)
            let candidate = try bundles.verify(digest: intent.targetRuntimeDigest)
            guard let host = capabilities.capabilities(
                profileID: (try await state.currentSpec(vmID: intent.vmID)).profileID) else {
                throw RuntimeUpdateError.invalidProfile
            }
            try RuntimeCompatibilityPolicy.validate(
                current: current, candidate: candidate, capabilities: host)
            _ = try await state.commitRuntimeUpdate(
                operationID: operationID, completedAt: Self.timestamp(now),
                idempotencyExpiresAt: Self.expiry(now))
        } catch {
            guard let code = Self.deterministicCode(error) else { throw error }
            _ = try await state.failRuntimeUpdate(
                operationID: operationID, errorCode: code,
                completedAt: Self.timestamp(now),
                idempotencyExpiresAt: Self.expiry(now))
        }
        return Self.recoveryResult(try await state.operation(id: operationID))
    }

    public func recover(now: Date = Date()) async -> [RuntimeUpdateRecoveryResult] {
        let intents: [RuntimeUpdateIntentSnapshot]
        do { intents = try await state.runtimeUpdatesForRecovery() }
        catch {
            return [RuntimeUpdateRecoveryResult(
                operationId: "recovery", state: "pending",
                errorCode: Self.publicCode(error))]
        }
        var results: [RuntimeUpdateRecoveryResult] = []
        for intent in intents {
            do { results.append(try await resume(operationID: intent.operationID, now: now)) }
            catch {
                results.append(RuntimeUpdateRecoveryResult(
                    operationId: intent.operationID, state: "pending",
                    errorCode: Self.publicCode(error)))
            }
        }
        return results
    }

    public static func publicCode(_ error: Error) -> String {
        deterministicCode(error) ?? {
            switch error {
            case StateStoreError.databaseFull, StateStoreError.busy,
                 StateStoreError.arithmeticOverflow,
                 RuntimeBundleError.resourceExhausted:
                return "RESOURCE_EXHAUSTED"
            case StateStoreError.idempotencyConflict: return "IDEMPOTENCY_CONFLICT"
            case StateStoreError.generationConflict: return "STALE_GENERATION"
            case StateStoreError.invalidState: return "INVALID_STATE"
            case StateStoreError.rollbackNotRetained: return "ROLLBACK_NOT_RETAINED"
            case StateStoreError.artifactUnavailable: return "RUNTIME_NOT_FOUND"
            case StateStoreError.notFound: return "NOT_FOUND"
            case RuntimeUpdateError.invalidRequest: return "INVALID_ARGUMENT"
            default: return "INTERNAL"
            }
        }()
    }

    private static func deterministicCode(_ error: Error) -> String? {
        switch error {
        case RuntimeBundleError.notFound, StateStoreError.artifactUnavailable:
            return "RUNTIME_NOT_FOUND"
        case RuntimeBundleError.untrusted: return "RUNTIME_UNTRUSTED"
        case RuntimeBundleError.corrupt: return "RUNTIME_CORRUPT"
        case RuntimeBundleError.incompatible, RuntimeUpdateError.invalidProfile:
            return "RUNTIME_INCOMPATIBLE"
        case StateStoreError.generationConflict: return "STALE_GENERATION"
        case StateStoreError.invalidState: return "INVALID_STATE"
        case StateStoreError.rollbackNotRetained: return "ROLLBACK_NOT_RETAINED"
        default: return nil
        }
    }

    private static func recoveryResult(
        _ operation: OperationSnapshot
    ) -> RuntimeUpdateRecoveryResult {
        RuntimeUpdateRecoveryResult(
            operationId: operation.id, state: operation.state.rawValue,
            errorCode: operation.errorCode)
    }

    private static func validDigest(_ value: String) -> Bool {
        guard value.utf8.count == 71, value.hasPrefix("sha256:") else { return false }
        return value.dropFirst(7).utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func expiry(_ date: Date) -> String {
        timestamp(date.addingTimeInterval(OperationService.idempotencyRetentionSeconds))
    }
}
