import Testing
@testable import KoalaClient

/// C62 (#496): `koala rm` of a VM the manager won't remove says what it is,
/// that nothing changed, and the command that fixes it.
@Test func removingARunningVMSaysToStopItFirst() {
    #expect(VMText.notRemovable(vm: "pipbox", state: "Running") == [
        "koala: pipbox is running; nothing was changed.",
        "  Stop it first: koala stop pipbox --wait, then koala rm pipbox",
    ])
    #expect(VMText.notRemovable(vm: "pipbox", state: "Starting") == [
        "koala: pipbox is starting; nothing was changed.",
        "  When koala list shows it Running: koala stop pipbox --wait, then koala rm pipbox",
    ])
    #expect(VMText.notRemovable(vm: "pipbox", state: "Degraded")?.first == "koala: pipbox is degraded; nothing was changed.")
}

@Test func eachStateTheManagerRefusesHasItsOwnFix() {
    #expect(VMText.notRemovable(vm: "web", state: "Stopping") == [
        "koala: web is stopping; nothing was changed.",
        "  When koala list shows it Stopped: koala rm web",
    ])
    #expect(VMText.notRemovable(vm: "web", state: "TerminationUnknown") == [
        "koala: web's end is unknown; nothing was changed.",
        "  Stop it first: koala stop web --wait, then koala rm web",
    ])
    #expect(VMText.notRemovable(vm: "web", state: "Deleting") == [
        "koala: web is already being removed; nothing was changed.",
        "  See it go: koala list",
    ])
}

@Test func removableOrUnknownStatesAreLeftToTheManager() {
    for state in ["Stopped", "Failed", "", "SomethingNew"] {
        #expect(VMText.notRemovable(vm: "web", state: state) == nil)
    }
}

@Test func aHostileNameIsEscapedInTheRefusal() {
    let lines = VMText.notRemovable(vm: "x\u{1b}[2J", state: "Running") ?? []
    #expect(!lines.isEmpty)
    #expect(!lines.joined().contains("\u{1b}"))
}
