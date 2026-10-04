import Foundation
import KoalaExecution
import KoalaRuntime

public protocol WakeDeadlineRescanning: Sendable {
    func notifyResumeOrWallClockChange() async throws
}

public protocol WakeCleanupRescanning: Sendable {
    func rescan() async throws
}

extension ExecutionEnforcer: WakeDeadlineRescanning {}
extension JobCleanupCoordinator: WakeCleanupRescanning {}

public struct WakeRecoveryPass: Codable, Equatable, Sendable {
    public let sequence: Int
    public let startedAt: Date
    public let deadlineRescanCompletedAt: Date?
    public let cleanupRescanCompletedAt: Date?
    public let deadlineError: String?
    public let cleanupError: String?
}

/// Runs deadline enforcement, then durable cleanup, after every host wake,
/// including dark wakes detected through clock divergence.
/// Wakes that arrive during a pass coalesce into exactly one further pass.
public actor WakeRecoveryCoordinator {
    private let deadlines: any WakeDeadlineRescanning
    private let cleanup: any WakeCleanupRescanning
    private var running = false
    private var pending = false
    private var passes: [WakeRecoveryPass] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(deadlines: any WakeDeadlineRescanning, cleanup: any WakeCleanupRescanning) {
        self.deadlines = deadlines; self.cleanup = cleanup
    }

    public nonisolated func observe(_ event: HostPowerEvent) {
        guard event.kind == .hasPoweredOn || event.kind == .resumed else { return }
        Task { await self.wake() }
    }

    public func wake() async {
        if running { pending = true; return }
        running = true
        repeat {
            pending = false
            await pass()
        } while pending
        running = false
        let waiters = idleWaiters; idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    public func completedPasses() -> [WakeRecoveryPass] { passes }

    public func waitUntilIdle() async {
        if !running { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func pass() async {
        let startedAt = Date()
        var deadlineDone: Date?
        var deadlineError: String?
        do {
            try await deadlines.notifyResumeOrWallClockChange()
            deadlineDone = Date()
        } catch { deadlineError = String(describing: error) }
        var cleanupDone: Date?
        var cleanupError: String?
        do {
            try await cleanup.rescan()
            cleanupDone = Date()
        } catch { cleanupError = String(describing: error) }
        passes.append(WakeRecoveryPass(
            sequence: passes.count + 1, startedAt: startedAt,
            deadlineRescanCompletedAt: deadlineDone,
            cleanupRescanCompletedAt: cleanupDone,
            deadlineError: deadlineError, cleanupError: cleanupError))
    }
}
