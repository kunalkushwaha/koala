import Testing
@testable import KoalaClient

// S04A2B1: what `--wait` prints for a finished operation.

private let id = "6c376bcc-e41d-4753-9066-ee42f32f3826"

@Test func aFinishedOperationIsOneLineWhenItFits() {
    #expect(OperationText.finished(state: "succeeded", id: id, code: nil, reason: nil)
        == ["succeeded \(id)"])
    #expect(OperationText.finished(state: "failed", id: id, code: "RESOURCE_ADMISSION_FAILED", reason: nil)
        == ["failed \(id) RESOURCE_ADMISSION_FAILED"])
    #expect(OperationText.finished(state: "failed", id: id, code: "EXEC_START_FAILED", reason: "no user ghost")
        == ["failed \(id) EXEC_START_FAILED: no user ghost"])
}

@Test func aLongReasonWrapsWithinOneHundredColumns() {
    let helper = OperationText.finished(
        state: "failed", id: id, code: "IMAGE_PREPARATION_FAILED",
        reason: "the image helper failed (exit status 86); run the command again")
    #expect(helper == [
        "failed \(id) IMAGE_PREPARATION_FAILED: the image helper failed (exit",
        "  status 86); run the command again",
    ])
    let interrupted = OperationText.finished(
        state: "failed", id: id, code: "IMAGE_PULL_INTERRUPTED",
        reason: "the manager restarted during the pull; run the command again")
    #expect(interrupted == [
        "failed \(id) IMAGE_PULL_INTERRUPTED: the manager restarted during the",
        "  pull; run the command again",
    ])
    let long = OperationText.finished(
        state: "failed", id: id, code: "IMAGE_PREPARATION_FAILED",
        reason: String(repeating: "word ", count: 80))
    #expect(long.count > 2 && long.allSatisfy { $0.count <= 100 })
    #expect(long.dropFirst().allSatisfy { $0.hasPrefix("  w") })
}

@Test func theManagersValuesAreEscaped() {
    let lines = OperationText.finished(
        state: "failed", id: id, code: "X\u{1b}[2J", reason: "bad\u{1b}]0;title\u{7}")
    #expect(lines.allSatisfy { !$0.contains("\u{1b}") && !$0.contains("\u{7}") })
}
