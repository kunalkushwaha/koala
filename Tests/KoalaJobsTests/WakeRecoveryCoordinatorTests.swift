import Foundation
import KoalaJobs
import KoalaRuntime
import Testing

private actor RecoveryLog {
    var entries: [String] = []
    func append(_ value: String) { entries.append(value) }
}

private actor PassGate {
    private var blocked = false
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var enteredWaiter: CheckedContinuation<Void, Never>?

    func block() { blocked = true }
    func pause() async {
        guard blocked else { return }
        blocked = false
        entered = true
        enteredWaiter?.resume(); enteredWaiter = nil
        await withCheckedContinuation { waiter = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
}

private struct TestFailure: Error {}

private struct FakeDeadlines: WakeDeadlineRescanning {
    let log: RecoveryLog
    let gate: PassGate
    let fail: Bool
    func notifyResumeOrWallClockChange() async throws {
        await log.append("deadline")
        await gate.pause()
        if fail { throw TestFailure() }
    }
}

private struct FakeCleanup: WakeCleanupRescanning {
    let log: RecoveryLog
    func rescan() async throws { await log.append("cleanup") }
}

@Test func wakeRecoveryEnforcesDeadlinesBeforeCleanup() async throws {
    let log = RecoveryLog()
    let coordinator = WakeRecoveryCoordinator(
        deadlines: FakeDeadlines(log: log, gate: PassGate(), fail: false),
        cleanup: FakeCleanup(log: log))
    await coordinator.wake()
    #expect(await log.entries == ["deadline", "cleanup"])
    let passes = await coordinator.completedPasses()
    #expect(passes.count == 1 && passes[0].deadlineError == nil)
    let pass = passes[0]
    let deadline = try #require(pass.deadlineRescanCompletedAt)
    let cleanup = try #require(pass.cleanupRescanCompletedAt)
    #expect(deadline <= cleanup)
}

@Test func wakeRecoveryCoalescesWakesDuringPassIntoOneFurtherPass() async throws {
    let log = RecoveryLog()
    let gate = PassGate()
    await gate.block()
    let coordinator = WakeRecoveryCoordinator(
        deadlines: FakeDeadlines(log: log, gate: gate, fail: false),
        cleanup: FakeCleanup(log: log))
    let first = Task { await coordinator.wake() }
    await gate.waitUntilEntered()
    await coordinator.wake()
    await coordinator.wake()
    await coordinator.wake()
    await gate.release()
    await first.value
    await coordinator.waitUntilIdle()
    #expect(await log.entries == ["deadline", "cleanup", "deadline", "cleanup"])
    #expect(await coordinator.completedPasses().map(\.sequence) == [1, 2])
}

@Test func wakeRecoveryContinuesCleanupAfterDeadlineFailure() async throws {
    let log = RecoveryLog()
    let coordinator = WakeRecoveryCoordinator(
        deadlines: FakeDeadlines(log: log, gate: PassGate(), fail: true),
        cleanup: FakeCleanup(log: log))
    await coordinator.wake()
    #expect(await log.entries == ["deadline", "cleanup"])
    let pass = try #require(await coordinator.completedPasses().first)
    #expect(pass.deadlineError != nil && pass.deadlineRescanCompletedAt == nil)
    #expect(pass.cleanupError == nil && pass.cleanupRescanCompletedAt != nil)
}

@Test func wakeRecoveryIgnoresSleepEventsAndRunsOnDarkWakeResume() async throws {
    let log = RecoveryLog()
    let coordinator = WakeRecoveryCoordinator(
        deadlines: FakeDeadlines(log: log, gate: PassGate(), fail: false),
        cleanup: FakeCleanup(log: log))
    coordinator.observe(.capture(.willSleep))
    try await Task.sleep(for: .milliseconds(100))
    #expect(await log.entries.isEmpty)
    coordinator.observe(.capture(.hasPoweredOn))
    for _ in 0..<100 where await coordinator.completedPasses().isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await log.entries == ["deadline", "cleanup"])
    coordinator.observe(.capture(.resumed, sleptNanoseconds: 90_000_000_000))
    for _ in 0..<100 where await coordinator.completedPasses().count < 2 {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await log.entries == ["deadline", "cleanup", "deadline", "cleanup"])
}
