import Foundation
import Testing
@testable import KoalaClient

// C37 (#412, #413): following an accepted change, and a name whose create
// failed or is still running.

private let now = ISO8601DateFormatter().date(from: "2026-11-07T10:00:00Z")!

@Test func aNameWhoseCreateFailedSaysWhenAndWhy() {
    let failed: [String: Any] = [
        "operationId": "op-1", "state": "failed", "errorCode": "RUNTIME_CORRUPT",
        "completedAt": "2026-11-07T09:58:00.000Z",
        "result": ["name": "dev", "reason": "a file of the VM's runtime is damaged (it no longer matches its digest); "
                   + "nothing was created. Fix: koala system install"]]
    #expect(MissingVMText.lines(name: "dev", latest: failed, now: now) == [
        "koala: no VM is named dev; its create failed 2 min ago: RUNTIME_CORRUPT: a file of the VM's runtime",
        "  is damaged (it no longer matches its digest); nothing was created.",
        "  Fix: koala system install",
    ])
    var bare = failed; bare["result"] = ["name": "dev"]
    #expect(MissingVMText.lines(name: "dev", latest: bare, now: now)
            == ["koala: no VM is named dev; its create failed 2 min ago: RUNTIME_CORRUPT.",
                "  See: koala operation inspect op-1"])
    // Without a reason, a known code says what it means.
    bare["errorCode"] = "IMAGE_PREPARATION_FAILED"
    #expect(MissingVMText.lines(name: "dev", latest: bare, now: now) == [
        "koala: no VM is named dev; its create failed 2 min ago: IMAGE_PREPARATION_FAILED (the image couldn't",
        "  be fetched or prepared; the manager's log says why).",
        "  See: koala operation inspect op-1",
    ])
    for line in MissingVMText.lines(name: "dev", latest: failed, now: now) ?? [] { #expect(line.count <= 100) }
}

@Test func aNameWhoseCreateIsRunningPointsToItsOperation() {
    let running: [String: Any] = ["operationId": "op-2", "state": "running", "result": ["name": "dev"]]
    #expect(MissingVMText.lines(name: "dev", latest: running, now: now) == [
        "koala: no VM is named dev yet: its create is still running.",
        "  Follow it: koala operation inspect op-2 --wait",
    ])
}

@Test func anOldFailureOrASuccessIsThePlain404() {
    let old: [String: Any] = ["operationId": "op-3", "state": "failed", "errorCode": "X",
                              "completedAt": "2026-11-06T09:59:59Z"]
    #expect(MissingVMText.lines(name: "dev", latest: old, now: now) == nil)
    let succeeded: [String: Any] = ["operationId": "op-4", "state": "succeeded", "completedAt": "2026-11-07T09:59:00Z"]
    #expect(MissingVMText.lines(name: "dev", latest: succeeded, now: now) == nil)
    #expect(MissingVMText.lines(name: "dev", latest: nil, now: now) == nil)
}

@Test func aNameIsEscaped() {
    let running: [String: Any] = ["operationId": "op-5", "state": "pending"]
    #expect(MissingVMText.lines(name: "a\u{1b}[31m", latest: running, now: now)?.first?.contains("\u{1b}") == false)
}

@Test func agoIsShort() {
    #expect(MissingVMText.ago(now.addingTimeInterval(-12), now) == "12 s ago")
    #expect(MissingVMText.ago(now.addingTimeInterval(-185), now) == "3 min ago")
    #expect(MissingVMText.ago(now.addingTimeInterval(-7300), now) == "2 h ago")
}

@Test func aFailedCreatesEventShowsTheVMName() {
    let (out, _) = EventRenderer.render(name: "operation.failed", data: [
        "recordedAt": "2026-11-07T00:57:27.350Z", "vmId": "8b0629fb-b41e-4f35-b110-8b31c2b4ff7b",
        "vmName": "c36probe", "transition": "vm.create", "errorCode": "RUNTIME_CORRUPT"],
        timeZone: TimeZone(identifier: "UTC")!)
    #expect(out == "2026-11-07 00:57:27  operation.failed      vm 8b0629fb  name=c36probe  "
            + "transition=vm.create error=RUNTIME_CORRUPT\n")
}

@Test func operationInspectParses() throws {
    let parsed = try CLIArguments.parse(["operation", "inspect", "--wait", "op-1"])
    #expect(parsed.verb == "operation-inspect" && parsed.arguments == ["op-1"] && parsed.wait)
    #expect(throws: CLIUsageError.self) { _ = try CLIArguments.parse(["operation", "inspect"]) }
}
