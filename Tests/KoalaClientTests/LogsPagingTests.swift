import Testing
@testable import KoalaClient

/// S01C3: `koala logs` waits for an ended execution's output to finish
/// ingesting instead of printing nothing.
@Test func logsPagingWaitsOnlyForAnEndedExecutionsIncompleteStream() {
    // Pages with entries keep reading while a cursor is offered.
    #expect(LogsPaging.after(entries: 3, cursor: true, complete: false, executionEnded: true, waitExpired: false) == .next)
    #expect(LogsPaging.after(entries: 3, cursor: true, complete: true, executionEnded: true, waitExpired: false) == .next)
    // Complete with nothing more: done.
    #expect(LogsPaging.after(entries: 0, cursor: true, complete: true, executionEnded: true, waitExpired: false) == .done)
    #expect(LogsPaging.after(entries: 2, cursor: false, complete: true, executionEnded: true, waitExpired: false) == .done)
    // The race: an ended execution, an empty incomplete page -> wait, then report.
    #expect(LogsPaging.after(entries: 0, cursor: true, complete: false, executionEnded: true, waitExpired: false) == .wait)
    #expect(LogsPaging.after(entries: 0, cursor: true, complete: false, executionEnded: true, waitExpired: true) == .incomplete)
    // A running execution (or the serial console) prints what is there.
    #expect(LogsPaging.after(entries: 0, cursor: true, complete: false, executionEnded: false, waitExpired: false) == .done)
}
