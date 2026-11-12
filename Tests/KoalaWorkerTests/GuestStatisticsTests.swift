import Foundation
import Testing
@testable import KoalaWorker

// W17B: a guest that is silent, slow or lying never holds up the worker.

@Test func guestFiguresAreCheckedAndBounded() {
    let ok = GuestStatistics.reported(
        memoryBytes: 100, memoryLimitBytes: 4096, cpuMicroseconds: 7, processes: 3)
    #expect(ok.available && ok.memoryLimitBytes == 4096)
    #expect(GuestStatistics.reported(memoryBytes: 1, memoryLimitBytes: .max, cpuMicroseconds: 1, processes: 1)
        .memoryLimitBytes == nil, "cgroup's \"max\" is no limit")
    for impossible in [
        GuestStatistics.reported(memoryBytes: .max, memoryLimitBytes: 0, cpuMicroseconds: 1, processes: 1),
        GuestStatistics.reported(memoryBytes: 1, memoryLimitBytes: 0, cpuMicroseconds: 1 << 53, processes: 1),
        GuestStatistics.reported(memoryBytes: 1, memoryLimitBytes: 0, cpuMicroseconds: 1, processes: .max),
    ] {
        #expect(impossible == .unavailable("the guest reported an impossible value"))
    }
    // The canonical form is stable and leaves absent figures out.
    #expect(String(decoding: GuestStatistics.unavailable("x").canonical, as: UTF8.self)
        == #"{"available":false,"reason":"x"}"#)
}

@Test func aSilentGuestIsAnsweredWithinTheDeadline() async {
    let gate = GuestStatisticsGate(timeout: .milliseconds(200))
    let started = ContinuousClock.now
    let answer = await gate.run {
        try await Task.sleep(for: .seconds(30))
        return .unavailable("unreachable")
    }
    #expect(answer == .unavailable("the guest did not answer in time"))
    // C58: it answered without waiting for the 30 s call. A bound this far
    // below 30 s shows that on a loaded host too; 2 s did not (#477).
    #expect(ContinuousClock.now - started < .seconds(15))
}

@Test func aStuckCallStaysTheOnlyOne() async {
    let gate = GuestStatisticsGate(timeout: .milliseconds(100))
    let calls = Counter()
    // A call that ignores cancellation and never ends on its own.
    let release = Release()
    _ = await gate.run {
        await calls.add()
        await release.wait()
        return .unavailable("late")
    }
    let second = await gate.run { await calls.add(); return .unavailable("second") }
    #expect(second == .unavailable("the guest has not answered the last request"))
    #expect(await calls.value == 1)
    // Once the stuck call ends, the guest is asked again.
    await release.open()
    try? await Task.sleep(for: .milliseconds(100))
    let third = await gate.run { .reported(memoryBytes: 1, memoryLimitBytes: 0, cpuMicroseconds: 1, processes: 1) }
    #expect(third.available)
}

@Test func aGuestErrorIsAnUnavailableAnswer() async {
    struct Refused: Error {}
    let answer = await GuestStatisticsGate().run { throw Refused() }
    #expect(answer == .unavailable("the guest refused the request"))
}

private actor Counter {
    var value = 0
    func add() { value += 1 }
}

private actor Release {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
}
