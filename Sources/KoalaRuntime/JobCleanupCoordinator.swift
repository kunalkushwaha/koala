import CryptoKit
import Foundation
import KoalaCore
import KoalaManager
import KoalaStorage

public protocol JobCleanupTimeSource: Sendable {
    func now() async -> Date
    func sleep(until deadline: Date) async throws
}

public struct SystemJobCleanupTimeSource: JobCleanupTimeSource {
    public init() {}
    public func now() async -> Date { Date() }
    public func sleep(until deadline: Date) async throws {
        let duration = max(0, deadline.timeIntervalSince(Date()))
        try await ContinuousClock().sleep(for: .seconds(duration))
    }
}

public actor JobCleanupCoordinator: JobCleanupScheduling {
    private let store: StateStore
    private let storage: DiskStorageService
    private let time: any JobCleanupTimeSource
    private var active: Set<String> = []
    private var timers: [String: Task<Void, Never>] = [:]

    public init(
        store: StateStore, storage: DiskStorageService,
        time: any JobCleanupTimeSource = SystemJobCleanupTimeSource()
    ) {
        self.store = store; self.storage = storage; self.time = time
    }

    public func start() async throws { try await rescan() }

    public func notifyCleanup(vmID: String) async { schedule(vmID: vmID) }

    public func rescan() async throws {
        let intents = try await store.pendingCleanupIntents()
        let pending = Set(intents.map(\.vmID))
        for vmID in Array(timers.keys) where !pending.contains(vmID) {
            timers.removeValue(forKey: vmID)?.cancel()
        }
        let now = await time.now()
        for intent in intents {
            if let retry = intent.retryAfter.flatMap(Self.parse), retry > now {
                schedule(vmID: intent.vmID, at: retry)
            } else {
                schedule(vmID: intent.vmID)
            }
        }
    }

    @_spi(Testing) public func processNow(vmID: String) async {
        timers.removeValue(forKey: vmID)?.cancel()
        await perform(vmID: vmID)
    }

    private func schedule(vmID: String, at deadline: Date? = nil) {
        timers.removeValue(forKey: vmID)?.cancel()
        if let deadline {
            let source = time
            timers[vmID] = Task { [weak self] in
                do { try await source.sleep(until: deadline) }
                catch { return }
                await self?.timerReached(vmID: vmID)
            }
        } else {
            Task { [weak self] in await self?.perform(vmID: vmID) }
        }
    }

    private func timerReached(vmID: String) async {
        timers.removeValue(forKey: vmID)
        await perform(vmID: vmID)
    }

    private func perform(vmID: String) async {
        guard active.insert(vmID).inserted else { return }
        defer { active.remove(vmID) }
        do {
            guard var intent = try await store.cleanupIntent(vmID: vmID),
                  intent.state != "armed", intent.state != "done" else { return }
            let now = await time.now()
            if let retry = intent.retryAfter.flatMap(Self.parse), retry > now {
                schedule(vmID: vmID, at: retry)
                return
            }
            if intent.state == "waiting_termination" {
                do {
                    intent = try await store.markCleanupRemovingIfTerminated(
                        vmID: vmID, checkpoint: "termination-confirmed")
                } catch StateStoreError.constraint(
                    "unterminated run blocks cleanup"
                ) { return }
            }
            guard intent.state == "removing" else { return }
            let timestamp = Self.timestamp(now)
            // An explicit removal (DELETE /v1/vms/{id}) records its own
            // remove operation on the intent; finish that one rather than
            // starting a second.
            var operationID = Self.stableUUID("job-cleanup:\(vmID)")
            if let recorded = intent.operationID,
               (try? await store.operation(id: recorded))?.kind == "remove" {
                operationID = recorded
            }
            _ = try await store.beginVMDeletion(LifecycleOperationRequest(
                id: operationID, vmID: vmID, kind: "remove", createdAt: timestamp))
            guard let deleting = try await store.cleanupIntent(vmID: vmID) else {
                throw StateStoreError.notFound("cleanup \(vmID)")
            }
            intent = deleting
            if Self.checkpointRank(intent.checkpoint) < 1 {
                _ = try await store.releaseOperationReservationsForCleanup(
                    vmID: vmID, releasedAt: timestamp)
                try await store.recordCleanupCheckpoint(
                    vmID: vmID, checkpoint: "operation-reservations-released")
                FaultPoints.hit("cleanup.reservations-released")
                guard let current = try await store.cleanupIntent(vmID: vmID) else {
                    throw StateStoreError.notFound("cleanup \(vmID)")
                }
                intent = current
            }
            if Self.checkpointRank(intent.checkpoint) < 2 {
                _ = try await store.detachVolumeAttachmentsForCleanup(vmID: vmID)
                try await store.recordCleanupCheckpoint(
                    vmID: vmID, checkpoint: "attachments-detached")
                FaultPoints.hit("cleanup.attachments-detached")
                guard let current = try await store.cleanupIntent(vmID: vmID) else {
                    throw StateStoreError.notFound("cleanup \(vmID)")
                }
                intent = current
            }
            if Self.checkpointRank(intent.checkpoint) < 3 {
                for disk in try await store.writableDisks(vmID: vmID) {
                    try await storage.cleanupWritableDisk(
                        id: disk.id, operationID: operationID)
                }
                try await store.recordCleanupCheckpoint(
                    vmID: vmID, checkpoint: "writable-disks-deleted")
                FaultPoints.hit("cleanup.disks-deleted")
            }
            _ = try await store.finishVMDeletion(
                vmID: vmID, operationID: operationID,
                completedAt: Self.timestamp(await time.now()))
            FaultPoints.hit("cleanup.finished")
            timers.removeValue(forKey: vmID)?.cancel()
        } catch {
            await retainAndRetry(vmID: vmID, error: error)
        }
    }

    private func retainAndRetry(vmID: String, error: Error) async {
        guard let intent = try? await store.cleanupIntent(vmID: vmID),
              ["waiting_termination", "removing"].contains(intent.state) else {
            return
        }
        let attempt = min(intent.attemptCount + 1, 30)
        let exponent = min(attempt, 8)
        let delay = min(pow(2.0, Double(exponent)), 300)
        let retry = (await time.now()).addingTimeInterval(delay)
        if let updated = try? await store.recordCleanupFailure(
            vmID: vmID, checkpoint: intent.checkpoint,
            retryAfter: Self.timestamp(retry), errorCode: Self.errorCode(error)) {
            _ = updated
            schedule(vmID: vmID, at: retry)
        }
    }

    private static func errorCode(_ error: Error) -> String {
        switch error {
        case StorageError.identityMismatch, StorageError.unsafePath:
            "STORAGE_IDENTITY_MISMATCH"
        case StorageError.diskBusy:
            "STORAGE_BUSY"
        case StorageError.hostSpaceExhausted:
            "STORAGE_SPACE_EXHAUSTED"
        case StateStoreError.databaseFull:
            "STATE_SPACE_EXHAUSTED"
        case StateStoreError.constraint, StateStoreError.invalidState:
            "STATE_CONFLICT"
        default:
            "CLEANUP_FAILED"
        }
    }

    private static func checkpointRank(_ value: String) -> Int {
        switch value {
        case "operation-reservations-released": 1
        case "attachments-detached": 2
        case "writable-disks-deleted": 3
        default: 0
        }
    }

    private static func parse(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func stableUUID(_ value: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }
}
