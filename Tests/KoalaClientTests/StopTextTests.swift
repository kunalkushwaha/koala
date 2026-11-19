import Testing
@testable import KoalaClient

/// #501: `koala stop` of a VM the manager won't stop now says what it is
/// doing, that nothing changed, and what to run.
@Test func eachStateTheManagerWontStopHasItsOwnFix() {
    #expect(VMText.notStoppable(vm: "pipbox", state: "Stopping") == [
        "koala: pipbox is already stopping; nothing was changed.",
        "  Wait for it: koala stop pipbox --wait",
    ])
    #expect(VMText.notStoppable(vm: "pipbox", state: "Starting") == [
        "koala: pipbox is starting; nothing was changed.",
        "  When koala list shows it Running: koala stop pipbox --wait",
    ])
    #expect(VMText.notStoppable(vm: "pipbox", state: "Creating") == [
        "koala: pipbox is being created; nothing was changed.",
        "  When koala list shows it Running: koala stop pipbox --wait",
    ])
    #expect(VMText.notStoppable(vm: "pipbox", state: "Deleting") == [
        "koala: pipbox is being removed; nothing was changed.",
        "  See it go: koala list",
    ])
}

@Test func statesTheManagerStopsOrAcceptsAreLeftToIt() {
    for state in ["Running", "Degraded", "TerminationUnknown", "Stopped", "Failed", "", "SomethingNew"] {
        #expect(VMText.notStoppable(vm: "web", state: state) == nil, "\(state)")
    }
}

@Test func aStopUnderWaySaysHowItEnded() {
    #expect(VMText.waitingForStop(vm: "pipbox") == "koala: pipbox is already stopping; waiting for that stop.")
    #expect(VMText.stopUnderWayEnded(vm: "pipbox", state: "Stopped") == (["pipbox stopped"], 0))
    for gone in ["Deleting", "Deleted", ""] {
        #expect(VMText.stopUnderWayEnded(vm: "pipbox", state: gone)
                == (["pipbox stopped and was removed (its cleanup policy)"], 0), "\(gone)")
    }
    #expect(VMText.stopUnderWayEnded(vm: "pipbox", state: "Failed") == ([
        "koala: pipbox failed while stopping.",
        "  Why: koala inspect pipbox",
    ], 1))
    #expect(VMText.stopUnderWayEnded(vm: "pipbox", state: "TerminationUnknown") == ([
        "koala: pipbox's stop ended with its end unknown.",
        "  Stop it again: koala stop pipbox --wait",
    ], 1))
    #expect(VMText.stopUnderWayEnded(vm: "pipbox", state: "Running") == ([
        "koala: pipbox is Running now, not Stopped.",
        "  See it: koala inspect pipbox",
    ], 1))
}

@Test func aHostileNameOrStateIsEscapedInTheStopText() {
    let refusal = VMText.notStoppable(vm: "x\u{1b}[2J", state: "Stopping") ?? []
    #expect(!refusal.isEmpty && !refusal.joined().contains("\u{1b}"))
    #expect(!VMText.waitingForStop(vm: "x\u{1b}[2J").contains("\u{1b}"))
    #expect(!VMText.stopUnderWayEnded(vm: "x", state: "Odd\u{1b}[2J").lines.joined().contains("\u{1b}"))
}
