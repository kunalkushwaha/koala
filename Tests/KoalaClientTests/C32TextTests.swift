import Foundation
import Testing
@testable import KoalaClient

// C32: refusals that say what to do, and tables that fit.

@Test func aJobsVMNamesTheCommandThatEndsIt() {
    let lines = VMText.jobOwned(vm: "run-5c7cb1c3", execution: "06e161b3-e97d-43ef-a77d-5b08841dfa31")
    #expect(lines == [
        "koala: run-5c7cb1c3 is a job's VM, which stops when its command ends; nothing was changed.",
        "  To end it now: koala execution cancel 06e161b3-e97d-43ef-a77d-5b08841dfa31 --wait",
    ])
    #expect(VMText.jobOwned(vm: "x\u{1b}[2J", execution: nil).joined().contains("koala inspect"))
    #expect(!VMText.jobOwned(vm: "x\u{1b}[2J", execution: nil).joined().contains("\u{1b}"))
}

@Test func logsOfAnEnvironmentSaysWhatToShowInstead() {
    let lines = VMText.noMainCommand(vm: "hello")
    #expect(lines == [
        "koala: hello has no main command (an environment VM), so it has no output of its own.",
        "  An exec's output: koala logs hello --execution ID; the console: koala logs hello --serial",
    ])
}

@Test func aGuestIOFailureSaysWhatToCheck() {
    #expect(CopyText.guestIO(vm: "box", toGuest: true)
            == "the VM couldn't write the copy, usually because its disk is full; nothing was changed. "
            + "See: koala exec box -- df -h")
    #expect(CopyText.guestIO(vm: "box", toGuest: false).hasPrefix("the VM couldn't read a file to copy"))
}

@Test func volumesAreATableWithVMsAndInUse() {
    let items: [[String: Any]] = [
        ["name": "scratch", "state": "ready", "capacityBytes": 256 << 20, "allocatedBytes": 3 << 20,
         "attachments": [["vmId": "a"]], "leased": true],
        ["name": "fs-browser-data", "state": "ready", "capacityBytes": 2048 << 20, "allocatedBytes": 157 << 20,
         "attachments": [], "leased": false],
    ]
    #expect(VolumeListing.table(items) == [
        "NAME             STATE  CAPACITY  USED     VMS  IN USE",
        "scratch          ready  256 MiB   3 MiB    1    yes",
        "fs-browser-data  ready  2048 MiB  157 MiB  0    no",
    ])
}

@Test func policyStatusIsATableByVMName() {
    let reply: [String: Any] = ["running": true, "runs": [
        ["vm": "76629abf-ba16-498c-9e1e-4040a6f57d3f", "run": "r-1", "grants": [
            ["name": "ollama", "policy": "ollama-use", "requests": 3, "refused": 2, "active": 0]]],
        ["vm": "117cfa2f-773f-48df-8ff5-7c746186f796", "run": "r-2", "grants": [
            ["name": "openai", "policy": "agent-openai", "requests": 1, "refused": 0, "active": 1]]],
    ]]
    #expect(PolicyListing.status(reply, names: ["76629abf-ba16-498c-9e1e-4040a6f57d3f": "probe"]) == [
        "VM        GRANT   POLICY        SENT  REFUSED  ACTIVE",
        "117cfa2f  openai  agent-openai  1     0        1",
        "probe     ollama  ollama-use    3     2        0",
    ])
    #expect(PolicyListing.status(["running": true, "runs": []], names: [:]) == ["No VM is using a broker grant."])
}

@Test func aLongLineWrapsWithinAHundredColumns() {
    let line = "  then waits, up to 120 s, until this succeeds in the VM: " + String(repeating: "word ", count: 20)
    let lines = CLIHelp.wrapLine(line, indent: 4)
    #expect(lines.count > 1 && lines.allSatisfy { $0.count <= 100 })
    #expect(lines[0].hasPrefix("  then waits") && lines.dropFirst().allSatisfy { $0.hasPrefix("    ") })
    #expect(lines.joined(separator: " ").split(separator: " ") == line.split(separator: " "))
    #expect(CLIHelp.wrapLine("short", indent: 2) == ["short"])
    // A padded column keeps its padding; the continuation goes under it.
    let parameter = "  origin      Your provider, if not OpenAI: one with the same API under /v1 (default: https://api.openai.com)"
    #expect(CLIHelp.wrapLine(parameter, indent: 14) == [
        "  origin      Your provider, if not OpenAI: one with the same API under /v1 (default:",
        "              https://api.openai.com)",
    ])
    // A word longer than the room stays whole.
    let url = "x " + String(repeating: "a", count: 120) + " y"
    #expect(CLIHelp.wrapLine(url, indent: 2) == ["x", "  " + String(repeating: "a", count: 120), "  y"])
}

// C33: a job that ended before its command says why, in one line.
@Test func aJobThatNeverStartedSaysWhy() {
    #expect(JobText.notStarted(code: "BOOT_FAILED")
            == ["koala: the job failed before its command ran: BOOT_FAILED (the VM didn't boot); nothing is left"])
    #expect(JobText.notStarted(code: "X\u{1b}[2J").joined().contains("X") && !JobText.notStarted(code: "X\u{1b}[2J").joined().contains("\u{1b}"))
    #expect(JobText.notStarted(code: nil).joined().contains("JOB_FAILED"))
}

// C32A (#388): a wrapped reason keeps its closing command whole, and a list
// breaks between its parts, so `6144 MiB` stays together.
@Test func aWrappedReasonKeepsItsCommandWhole() {
    let path = "/Users/someone/projects/koala-demo/d/out"
    let lines = OperationText.line("failed 1c5b9a91-669f-4b17-80d1-6ef49660116c GRANT_REQUIRED", reason:
        "a writable shared folder must be yours alone; other users can write to \(path). "
        + "Share it read-only, or make it yours. Fix: chmod go-w \(path)")
    #expect(lines.last == "  Fix: chmod go-w \(path)")
    #expect(lines.allSatisfy { $0.count <= 100 })
    #expect(lines.dropLast().joined(separator: " ").split(separator: " ").joined(separator: " ")
            .hasSuffix("Share it read-only, or make it yours."))
    // A command longer than a line is still one line.
    let long = "/tmp/" + String(repeating: "x", count: 100)
    let wide = OperationText.line("failed op GRANT_REQUIRED", reason: "other users can write to \(long). Fix: chmod go-w \(long)")
    #expect(wide.last == "  Fix: chmod go-w \(long)")
    let copy = OperationText.line("koala: the copy failed: TRANSFER_IO", reason: CopyText.guestIO(vm: "box", toGuest: true))
    #expect(copy.last == "  See: koala exec box -- df -h")
    // A short reason stays on one line.
    #expect(OperationText.line("failed op X", reason: "short. Fix: run y") == ["failed op X: short. Fix: run y"])
}

@Test func aListBreaksBetweenItsParts() {
    let line = "  VM c32-h: docker.io/nousresearch/hermes-agent:latest, lean service, 2 CPUs, 2048 MiB memory, 6144 MiB disk"
    #expect(CLIHelp.wrapLine(line, indent: 4, between: ", ") == [
        "  VM c32-h: docker.io/nousresearch/hermes-agent:latest, lean service, 2 CPUs, 2048 MiB memory,",
        "    6144 MiB disk",
    ])
    #expect(CLIHelp.wrapLine("a, b", indent: 2, between: ", ") == ["a, b"])
}
