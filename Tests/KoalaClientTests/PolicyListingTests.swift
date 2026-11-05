import Foundation
import Testing
@testable import KoalaClient

// B01A2b2 (#218): `koala policy list` and `koala policy check` say which
// policies the broker couldn't load, and why, in readable text.

private let refused = "macOS refused koala-broker credential fs-trial-openai (status -128): "
    + "run koala policy check and choose Always Allow"

nonisolated(unsafe) private let policies: [[String: Any]] = [
    ["name": "claw-openai", "disabled": false, "loaded": true, "credential": "claw-openai",
     "template": ["name": "openai", "version": 1, "groups": ["chat"]]],
    ["name": "fs-trial-openai", "disabled": false, "loaded": false, "credential": "fs-trial-openai", "reason": refused],
    ["name": "old", "disabled": true, "loaded": true],
    ["name": "broken", "disabled": false, "loaded": false, "error": "policy: missing field body"],
]

@Test func thePolicyListIsATableThatPointsToTheReasons() {
    #expect(PolicyListing.table(policies, templates: ["claw-openai": "openai v1"]) == [
        "NAME             STATE       TEMPLATE",
        "claw-openai      enabled     openai v1",
        "fs-trial-openai  not loaded",
        "old              disabled",
        "broken           invalid",
        "",
        "Why: koala policy check",
    ])
    // `policy check` prints the reasons itself.
    #expect(PolicyListing.table(policies, templates: [:], pointer: false).last == "broken           invalid")
    // Every policy loaded: no pointer.
    #expect(PolicyListing.table([policies[0]], templates: [:]) == ["NAME         STATE    TEMPLATE", "claw-openai  enabled"])
}

@Test func whileTheBrokerIsStoppedTheStateIsTheStoredOne() {
    // No `loaded` without a running broker (listing doesn't start it).
    #expect(PolicyListing.state(["name": "p", "disabled": false]) == "enabled")
    #expect(PolicyListing.state(["name": "p", "disabled": true]) == "disabled")
    #expect(PolicyListing.state(["name": "p", "disabled": false, "error": "bad"]) == "invalid")
}

@Test func theReasonsWrapUnderTheirColumn() {
    #expect(PolicyListing.reasons(policies) == [
        "POLICY           NOT LOADED BECAUSE",
        "fs-trial-openai  macOS refused koala-broker credential fs-trial-openai (status -128): run",
        "                 koala policy check and choose Always Allow",
        "broken           invalid: policy: missing field body",
    ])
    #expect(PolicyListing.reasons([policies[0], policies[2]]).isEmpty)
    // C29 (#362): the command that fixes it stays on one line.
    let v1 = PolicyListing.reasons([["name": "fs-trial-openai", "loaded": false,
                                     "error": "version 1 policies are no longer read; upgrade it: koala policy upgrade fs-trial-openai --yes"]])
    #expect(v1.contains("                 koala policy upgrade fs-trial-openai --yes"), "\(v1)")
    // Text after " koala " that is longer than a line still wraps as words.
    let long = "runs koala " + (1...30).map { "word\($0)" }.joined(separator: " ")
    #expect(TemplateListing.commandUnits(long, 40).count > 2)
    #expect(TemplateListing.commandUnits("fix: koala policy check", 40) == ["fix:", "koala policy check"])
    for line in PolicyListing.reasons(policies) + [PolicyListing.checkNote] { #expect(line.count <= 100, "\(line)") }
}

@Test func inspectShowsTheReasonBesideItsLabel() {
    let lines = PolicyListing.inspectState("enabled", reason: refused)
    #expect(lines == [
        "enabled; not loaded:",
        "macOS refused koala-broker credential fs-trial-openai (status -128): run koala policy",
        "check and choose Always Allow",
    ])
    #expect(lines.allSatisfy { 13 + $0.count <= 100 })  // InspectRenderer's two-space indent and 11-wide label
    #expect(PolicyListing.inspectState("disabled", reason: nil) == ["disabled"])
}

@Test func aStoredPolicyThatDidntLoadWrapsItsReason() {
    let reason = "macOS refused koala-broker credential koala-b01a2b2-canary-3 (status -128): "
        + "run koala policy check and choose Always Allow"
    let lines = PolicyListing.storedNotLoaded("policy b01a2b2-three stored, not loaded", reason: reason)
    #expect(lines == [
        "policy b01a2b2-three stored, not loaded:",
        "  macOS refused koala-broker credential koala-b01a2b2-canary-3 (status -128): run koala policy check",
        "  and choose Always Allow",
    ])
    #expect(lines.allSatisfy { $0.count <= 100 })
    #expect(PolicyListing.storedNotLoaded("koala: stored, not loaded", reason: "credential k1 is not stored: koala credential set k1")
            == ["koala: stored, not loaded:", "  credential k1 is not stored: koala credential set k1"])
    #expect(!PolicyListing.storedNotLoaded("p", reason: "r\u{1b}[2J").joined().unicodeScalars.contains { $0.value == 0x1b })
}

@Test func onlyPoliciesWithACredentialCanNeedApproval() {
    #expect(PolicyListing.usesCredentials(policies))
    #expect(!PolicyListing.usesCredentials([policies[2], policies[3]]))
    #expect(PolicyListing.checkNote
            == "koala: reading the broker's credentials; if macOS asks to allow koala-broker, choose Always Allow")
}

@Test func policyCheckParses() throws {
    let parsed = try CLIArguments.parse(["policy", "check"])
    #expect(parsed.verb == "policy-check")
    #expect(throws: (any Error).self) { try CLIArguments.parse(["policy", "check", "extra"]) }
}

@Test func terminalControlsInNamesAndReasonsAreEscaped() {
    let hostile: [[String: Any]] = [["name": "p\u{1b}[31m", "disabled": false, "loaded": false, "reason": "r\u{1b}]0;x\u{07}"]]
    for line in PolicyListing.table(hostile, templates: [:]) + PolicyListing.reasons(hostile) {
        #expect(!line.unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x07 }, "\(line)")
    }
}
