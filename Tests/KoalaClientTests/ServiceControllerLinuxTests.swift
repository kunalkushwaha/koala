// L06F2: the Linux service controller checks the unit and the manager's
// digest before it acts.
#if os(Linux)
import Crypto
import Foundation
import KoalaSystem
import Testing
@testable import KoalaClient

private final class Calls: @unchecked Sendable {
    var values: [[String]] = []
}

private func installation() throws -> (URL, URL, URL) {
    let root = URL(fileURLWithPath: "/tmp/l06f2-ctl-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let manager = root.appendingPathComponent("koala-manager"), configuration = root.appendingPathComponent("manager.json")
    let body = Data("#!/bin/sh\n".utf8)
    try body.write(to: manager); _ = chmod(manager.path, 0o700)
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    try JSONSerialization.data(withJSONObject: ["workerCodeIdentifier": "sha256:" + digest]).write(to: configuration)
    let unit = root.appendingPathComponent(ManagerServiceUnit.name)
    try Data(ManagerServiceUnit(executable: manager.path, configuration: configuration.path,
                                log: root.appendingPathComponent("manager.log").path).text.utf8).write(to: unit)
    _ = chmod(unit.path, 0o644)
    return (root, unit, manager)
}

@Test func aVerifiedServiceIsStartedAndStoppedThroughSystemd() throws {
    let (root, unit, manager) = try installation(); defer { try? FileManager.default.removeItem(at: root) }
    let calls = Calls()
    let controller = KoalaServiceController(unit: unit) { calls.values.append($0); return (0, "") }
    #expect(try controller.verify().executable == manager.path)
    try controller.kickstart()
    try controller.terminate()
    #expect(calls.values == [["start", "koala-manager.service"],
                             ["kill", "--signal=SIGTERM", "--kill-whom=main", "koala-manager.service"]])
}

@Test func anUntrustedServiceIsRefusedBeforeAnyAction() throws {
    let (root, unit, manager) = try installation(); defer { try? FileManager.default.removeItem(at: root) }
    let calls = Calls()
    let controller = KoalaServiceController(unit: unit) { calls.values.append($0); return (0, "") }
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: manager)  // not the configured digest
    #expect(throws: ServiceControlError.untrusted("the manager executable does not match its configuration's digest")) {
        try controller.kickstart()
    }
    #expect(calls.values.isEmpty)
    _ = chmod(unit.path, 0o666)
    #expect(throws: ServiceControlError.untrusted("the service unit is not a private regular file")) { _ = try controller.verify() }
    _ = chmod(unit.path, 0o644)
    try Data("[Service]\nExecStart=/bin/sh\n".utf8).write(to: unit)
    #expect(throws: ServiceControlError.untrusted("the service unit is not one koala system install wrote")) { _ = try controller.verify() }
    #expect(throws: ServiceControlError.notInstalled("no /nonexistent/unit")) {
        _ = try KoalaServiceController(unit: URL(fileURLWithPath: "/nonexistent/unit")) { _ in (0, "") }.verify()
    }
}
#endif
