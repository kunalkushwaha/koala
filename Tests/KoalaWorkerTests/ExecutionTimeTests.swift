import Foundation
import Testing
@testable import KoalaWorker

/// C24 (#276): the guest's exit time and the host's start time come from two
/// clocks; a finish is never recorded before its start.
private func date(_ text: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: text)!
}

@Test func anExitBeforeTheRecordedStartIsRecordedAtTheStart() {
    // #272's row: started 20.640, the guest's exit 20.632.
    #expect(WorkerBackendChecks.exitTime(
        exitedAt: date("2026-10-31T13:53:20.632Z"), startedAt: "2026-10-31T13:53:20.640Z")
        == "2026-10-31T13:53:20.640Z")
}

@Test func anExitAfterTheStartKeepsTheGuestsTime() {
    #expect(WorkerBackendChecks.exitTime(
        exitedAt: date("2026-10-31T13:53:21.500Z"), startedAt: "2026-10-31T13:53:20.640Z")
        == "2026-10-31T13:53:21.500Z")
    #expect(WorkerBackendChecks.exitTime(
        exitedAt: date("2026-10-31T13:53:20.640Z"), startedAt: "2026-10-31T13:53:20.640Z")
        == "2026-10-31T13:53:20.640Z")
}

@Test func withoutAKnownStartTheGuestsTimeIsKept() {
    #expect(WorkerBackendChecks.exitTime(exitedAt: date("2026-10-31T13:53:20.632Z"), startedAt: nil)
        == "2026-10-31T13:53:20.632Z")
    #expect(WorkerBackendChecks.exitTime(exitedAt: date("2026-10-31T13:53:20.632Z"), startedAt: "not a time")
        == "2026-10-31T13:53:20.632Z")
}
