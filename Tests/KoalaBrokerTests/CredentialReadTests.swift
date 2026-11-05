import Foundation
@testable import KoalaBroker
#if canImport(Security)
import Security
#endif
import Testing

// B01A2b2 (#218): a credential the broker can't read says why, a read waiting
// on a macOS prompt doesn't hold up a reload, and an approval given late
// loads the policy.

private func policy(_ name: String, credential: String) -> [String: Any] {
    let document: [String: Any] = [
        "version": 2, "name": name, "upstream": ["origin": "https://api.example.com"],
        "keys": ["api": credential], "add": [["header": "authorization", "value": "Bearer {key:api}"]],
        "rules": [["method": "GET", "path": "/v1/models"]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 10, "concurrency": 2, "responseMiB": 1, "timeoutSeconds": 30, "idleSeconds": 10],
    ]
    let text = String(decoding: try! JSONSerialization.data(withJSONObject: document), as: UTF8.self)
    return ["name": name, "json": text]
}

private struct Refused: Error, CustomStringConvertible { let description: String }

/// A stand-in read: blocks until released, counts its calls.
private final class GatedRead: @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    let outcome: Result<BrokerCredential, Error>
    init(_ outcome: Result<BrokerCredential, Error>) { self.outcome = outcome }
    func read(_ name: String) -> Result<BrokerCredential, Error> {
        lock.withLock { calls += 1 }
        gate.wait()
        return outcome
    }
}

private func auditLines(_ path: String) -> [[String: Any]] {
    (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").compactMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    } ?? []
}

private func temporaryAudit() -> String {
    NSTemporaryDirectory() + "b01a2b2-\(UUID().uuidString).jsonl"
}

@Test func aWaitingReadIsReportedPendingAndNotStartedTwice() throws {
    let gated = GatedRead(.success(try BrokerCredential(Array("secret-value-1".utf8))))
    let reader = CredentialReader { gated.read($0) }
    let late = DispatchSemaphore(value: 0)
    reader.onLate { late.signal() }

    let first = reader.credential("c1", deadline: .now() + 0.2)
    #expect(throws: PolicyError("macOS is asking whether koala-broker may use credential c1: choose Always Allow")) {
        try first.get()
    }
    // Still waiting: answered at once, and no second prompt is started.
    let started = Date()
    #expect(throws: PolicyError.self) { try reader.credential("c1", deadline: .now() + 5).get() }
    #expect(Date().timeIntervalSince(started) < 1)
    #expect(gated.count == 1)

    gated.gate.signal()  // the user answers after the reload stopped waiting
    #expect(late.wait(timeout: .now() + 5) == .success)
    // The late result is used once, then the credential is read again.
    #expect(try reader.credential("c1", deadline: .now() + 1).get().raw == Array("secret-value-1".utf8))
    gated.gate.signal()
    #expect(try reader.credential("c1", deadline: .now() + 5).get().raw == Array("secret-value-1".utf8))
    #expect(gated.count == 2)
}

@Test func aReadThatFinishesInTimeIsUsedAtOnce() throws {
    let reader = CredentialReader { _ in .failure(Refused(description: "refused")) }
    #expect(throws: Refused.self) { try reader.credential("c1", deadline: .now() + 5).get() }
}

@Test func theEngineReportsWhyAPolicyDidntLoadAndReloadsOnALateApproval() throws {
    let audit = temporaryAudit()
    defer { unlink(audit) }
    let gated = GatedRead(.success(try BrokerCredential(Array("secret-value-1".utf8))))
    let store = PolicyStore(directory: nil, keychain: nil, readSeconds: 0.2) { gated.read($0) }
    let engine = BrokerEngine(store: store, audit: try BrokerAudit(path: audit))

    let message = try JSONSerialization.data(withJSONObject: ["op": "policies", "items": [policy("p1", credential: "c1")]])
    let reply = engine.handleControl(Array(message), descriptor: nil)
    let reason = "macOS is asking whether koala-broker may use credential c1: choose Always Allow"
    #expect(reply["errors"] as? [String] == ["p1: \(reason)"])
    let status = engine.handleControl(Array(#"{"op":"status"}"#.utf8), descriptor: nil)
    #expect(status["notLoaded"] as? [String: String] == ["p1": reason])
    let pushed = auditLines(audit).last { $0["event"] as? String == "policies" }
    #expect(pushed?["failed"] as? [String] == ["p1"])
    #expect(pushed?["errors"] as? Int == 1)
    #expect(!(try String(contentsOfFile: audit, encoding: .utf8)).contains("macOS"))  // names only

    gated.gate.signal()  // approved late: the broker reloads by itself
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, auditLines(audit).last(where: { $0["event"] as? String == "reload" }) == nil {
        usleep(20_000)
    }
    let reloaded = auditLines(audit).last { $0["event"] as? String == "reload" }
    #expect(reloaded?["policies"] as? Int == 1)
    #expect(reloaded?["failed"] as? [String] == [])
    let after = engine.handleControl(Array(#"{"op":"status"}"#.utf8), descriptor: nil)
    #expect(after["notLoaded"] as? [String: String] == [:])
}

#if canImport(Security)
@Test func eachKeychainStatusHasAReasonAndAFix() {
    #expect(BrokerCredential.readFailure(name: "k1", status: errSecItemNotFound)
            == "credential k1 is not stored: koala credential set k1")
    #expect(BrokerCredential.readFailure(name: "k1", status: errSecUserCanceled)
            == "macOS refused koala-broker credential k1 (status -128): run koala policy check and choose Always Allow")
    #expect(BrokerCredential.readFailure(name: "k1", status: errSecAuthFailed)
            == "macOS refused koala-broker credential k1 (status -25293): run koala policy check and choose Always Allow")
    #expect(BrokerCredential.readFailure(name: "k1", status: errSecInteractionNotAllowed)
            == "macOS couldn't ask about credential k1 (status -25308; screen locked?): run koala policy check")
    #expect(BrokerCredential.readFailure(name: "k1", status: errSecParam)
            == "credential k1 can't be read (keychain status -50)")
}

/// A real item the broker didn't create: made by `/usr/bin/security` in a
/// temporary keychain, so it trusts that tool only, as an item an earlier
/// broker made trusts that broker. Interaction is off, so the read is refused
/// instead of prompting; deleting it is refused too (only its owner may).
@Test(.serialized) func anItemAnotherProgramMadeIsRefusedWithTheReason() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("b01a2b2-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keychain = directory.appendingPathComponent("t.keychain-db").path
    func security(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #expect(try security(["create-keychain", "-p", "b01a2b2", keychain]) == 0)
    defer { _ = try? security(["delete-keychain", keychain]) }
    #expect(try security(["unlock-keychain", "-p", "b01a2b2", keychain]) == 0)
    #expect(try security(["add-generic-password", "-s", BrokerCredential.credentialService, "-a", "foreign",
                          "-w", "secret-value-2", keychain]) == 0)

    SecKeychainSetUserInteractionAllowed(false)
    defer { SecKeychainSetUserInteractionAllowed(true) }
    #expect(throws: PolicyError("macOS refused koala-broker credential foreign (status -25293): "
                                + "run koala policy check and choose Always Allow")) {
        _ = try BrokerCredential.load(name: "foreign", keychain: keychain)
    }
    #expect(throws: PolicyError("credential missing is not stored: koala credential set missing")) {
        _ = try BrokerCredential.load(name: "missing", keychain: keychain)
    }
    #expect(throws: BrokerCredentialNotOwner.self) { _ = try BrokerCredential.delete(name: "foreign", keychain: keychain) }
    #expect(try BrokerCredential.exists(name: "foreign", keychain: keychain))
}
#endif
