import KoalaSystem
import Foundation
import Testing
@testable import KoalaClient

// L01B1: KoalaServiceController (launchd, code signing) exists only on macOS;
// the systemd controller is L06.
#if canImport(Darwin)
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String]] = []
    var all: [[String]] { lock.withLock { values } }
    func add(_ value: [String]) { lock.withLock { values.append(value) } }
}

private func run(_ path: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
    try? process.run(); process.waitUntilExit()
    return process.terminationStatus
}

private func binary(_ directory: URL, _ name: String, identifier: String?) throws -> String {
    let source = directory.appendingPathComponent("\(name).c")
    try "int main(void){return 0;}\n".write(to: source, atomically: true, encoding: .utf8)
    let output = directory.appendingPathComponent(name).path
    #expect(run("/usr/bin/cc", ["-o", output, source.path]) == 0)
    if let identifier {
        #expect(run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, output]) == 0)
    } else {
        _ = run("/usr/bin/codesign", ["--remove-signature", output])
    }
    return output
}

private func plist(_ url: URL, label: String, arguments: [String], mode: mode_t = 0o644,
                   abandon: Bool? = true) throws {
    var object: [String: Any] = ["Label": label, "ProgramArguments": arguments]
    if let abandon { object["AbandonProcessGroup"] = abandon }
    let data = try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    try data.write(to: url)
    chmod(url.path, mode)
}

@Test func onlyTheVerifiedInstalledJobIsControlled() throws {
    let directory = URL(fileURLWithPath: "/tmp/kscv-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let signed = try binary(directory, "manager", identifier: "dev.koala.manager")
    let other = try binary(directory, "other", identifier: "dev.example.other")
    let unsigned = try binary(directory, "unsigned", identifier: nil)
    let calls = Calls()
    let path = directory.appendingPathComponent("dev.koala.manager.plist")
    func controller(status: Int32 = 0) -> KoalaServiceController {
        KoalaServiceController(plist: path, expectedIdentifier: "dev.koala.manager") { arguments in
            calls.add(arguments); return (status, "")
        }
    }
    let good = [signed, "--config", "/tmp/manager.json"]

    #expect(throws: ServiceControlError.self) { _ = try controller().verify() }   // absent
    let refusals: [(String, [String], mode_t)] = [
        ("dev.koala.other", good, 0o644),
        ("dev.koala.manager", [signed, "--config"], 0o644),
        ("dev.koala.manager", ["relative", "--config", "/tmp/m.json"], 0o644),
        ("dev.koala.manager", [signed, "--other", "/tmp/m.json"], 0o644),
        ("dev.koala.manager", good, 0o664),
        ("dev.koala.manager", [other, "--config", "/tmp/m.json"], 0o644),
        ("dev.koala.manager", [unsigned, "--config", "/tmp/m.json"], 0o644),
    ]
    for (label, arguments, mode) in refusals {
        try? FileManager.default.removeItem(at: path)
        try plist(path, label: label, arguments: arguments, mode: mode)
        #expect(throws: ServiceControlError.self, "\(label) \(arguments) \(String(mode, radix: 8))") {
            try controller().kickstart()
        }
    }
    // A symlinked plist is never followed.
    try FileManager.default.removeItem(at: path)
    let real = directory.appendingPathComponent("real.plist")
    try plist(real, label: "dev.koala.manager", arguments: good)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: real)
    #expect(throws: ServiceControlError.self) { try controller().kickstart() }
    // launchd must not kill the workers when the manager exits.
    for abandon in [false, nil] as [Bool?] {
        try FileManager.default.removeItem(at: path)
        try plist(path, label: "dev.koala.manager", arguments: good, abandon: abandon)
        #expect(throws: ServiceControlError.self) { try controller().kickstart() }
    }
    #expect(calls.all.isEmpty, "no launchctl call after a failed verification")

    try FileManager.default.removeItem(at: path)
    try plist(path, label: "dev.koala.manager", arguments: good)
    #expect(try controller().verify() == KoalaServiceInstallation(executable: signed, configuration: "/tmp/manager.json"))
    try controller().kickstart()
    try controller().terminate()
    #expect(calls.all == [["kickstart", "gui/\(getuid())/dev.koala.manager"],
                          ["kill", "SIGTERM", "gui/\(getuid())/dev.koala.manager"]])
    #expect(throws: ServiceControlError.notInstalled("launchd has no loaded job gui/\(getuid())/dev.koala.manager: ")) {
        try controller(status: 113).kickstart()
    }
}
#endif

@Test func newCommandsParseStrictly() throws {
    #expect(try CLIArguments.parse(["system", "stop", "--stop-vms"]).verb == "system-stop")
    #expect(try CLIArguments.parse(["inspect", "vm", "--export"]).export)
    let update = try CLIArguments.parse(["runtime", "update", "vm", "--bundle", "sha256:x", "--rollback"])
    #expect(update.verb == "runtime-update" && update.rollback && update.bundle == "sha256:x")
    #expect(try CLIArguments.parse(["image", "pull", "alpine:3"]).arguments == ["alpine:3"])
    for bad in [["system"], ["system", "reboot"], ["stop", "vm", "--stop-vms"], ["list", "--export"],
                ["runtime", "update", "vm"], ["image", "pull"], ["config", "validate"],
                ["image", "list", "--registry-login", "x"], ["start", "vm", "--rollback"]] {
        #expect(throws: CLIUsageError.self, "\(bad)") { _ = try CLIArguments.parse(bad) }
    }
}

@Test func createFlagsBuildTheSpec() throws {
    let flags = try CLIArguments.parse(["create", "dev", "--image", "catalog:ubuntu", "--profile", "full"])
    #expect(NSDictionary(dictionary: try FlagSpec.make(flags)) == NSDictionary(dictionary: [
        "name": "dev", "mode": "environment", "profile": "full",
        "image": ["kind": "catalog", "reference": "ubuntu", "platform": "\(HostPlatform.guest)"]]))
    let oci = try CLIArguments.parse(["create", "job1", "--image", "r.example/a:1", "--mode", "job",
                                      "--cpus", "2", "--memory", "1024"])
    #expect(NSDictionary(dictionary: try FlagSpec.make(oci)) == NSDictionary(dictionary: [
        "name": "job1", "mode": "job",
        "image": ["kind": "oci", "reference": "r.example/a:1", "platform": "\(HostPlatform.guest)"],
        "resources": ["vcpus": 2, "memoryMiB": 1024, "diskMiB": 1024]]))
    // C32: a resource not given is the profile's default, as with none given.
    let lean = try CLIArguments.parse(["create", "a", "--image", "r.example/a:1", "--cpus", "2"])
    #expect(NSDictionary(dictionary: try FlagSpec.make(lean)["resources"] as! [String: Any])
            == NSDictionary(dictionary: ["vcpus": 2, "memoryMiB": 256, "diskMiB": 1024]))
    let full = try CLIArguments.parse(["create", "b", "--catalog", "ubuntu", "--disk", "9000"])
    #expect(NSDictionary(dictionary: try FlagSpec.make(full)["resources"] as! [String: Any])
            == NSDictionary(dictionary: ["vcpus": 2, "memoryMiB": 1024, "diskMiB": 9000]))
    for bad in [["create", "x"], ["create", "x", "--image", "a", "--catalog", "b"],
                ["create", "-f", "a.json", "--image", "a"], ["create", "x", "--image", "a", "--cpus", "two"],
                ["create", "--image", "a"]] {
        #expect(throws: CLIUsageError.self, "\(bad)") { _ = try CLIArguments.parse(bad) }
    }
}

@Test func logRenderingEscapesGuestControlBytes() throws {
    let hostile = Data("ok\tcol\n\u{1b}]0;owned\u{07}\u{1b}[2J\u{9b}31m\u{202e}rev\r\n".utf8)
    let (out, err) = LogRenderer.render(["channel": "stdout", "data": hostile.base64EncodedString()])
    #expect(err.isEmpty && out.hasPrefix("ok\tcol\n"))
    for byte in out.utf8 where byte < 0x20 { #expect(byte == 0x0a || byte == 0x09, "raw control \(byte)") }
    #expect(!out.contains("\u{1b}") && !out.contains("\u{202e}") && !out.contains("\u{9b}"))
    let (gapOut, gapErr) = LogRenderer.render(["channel": "stderr", "gap": ["reason": "evicted\u{1b}", "bytes": 12]])
    #expect(gapOut.isEmpty && gapErr == "[gap: 12 bytes, evicted\\u{1b}]\n")
    let stderr = LogRenderer.render(["channel": "stderr", "data": Data("e\n".utf8).base64EncodedString()])
    #expect(stderr.stdout.isEmpty && stderr.stderr == "e\n")
}

@Test func logsFlagsParseStrictly() throws {
    let follow = try CLIArguments.parse(["logs", "box", "--execution", "e1", "--follow", "--run", "r1"])
    #expect(follow.verb == "logs" && follow.execution == "e1" && follow.follow && follow.run == "r1")
    #expect(try CLIArguments.parse(["logs", "box", "--serial", "--json"]).serial)
    // W09B2: no flag reads the current run's primary process; --run needs a stream.
    let primary = try CLIArguments.parse(["logs", "box", "--follow"])
    #expect(primary.execution == nil && !primary.serial && primary.follow)
    let update = try CLIArguments.parse(["update", "box", "-f", "vm.json", "--wait"])
    #expect(update.verb == "update" && update.file == "vm.json" && update.wait)
    for bad in [["logs", "box", "--run", "r1"], ["logs", "box", "--serial", "--execution", "e"], ["logs", "--serial"],
                ["list", "--follow"], ["start", "box", "--serial"], ["update", "box"], ["update", "-f", "vm.json"]] {
        #expect(throws: CLIUsageError.self, "\(bad)") { _ = try CLIArguments.parse(bad) }
    }
}

@Test func eventBlocksParseAndRenderEscaped() throws {
    let block = Data("id: 7\nevent: operation.failed\ndata: {\"sequence\":7,\"recordedAt\":\"t\",\"kind\":\"operation.failed\",\"vmId\":\"vm-1\",\"errorCode\":\"X\\u001b[2J\"}".utf8)
    let (name, data) = try #require(EventRenderer.parse(block))
    #expect(name == "operation.failed" && data["vmId"] as? String == "vm-1")
    let (out, err) = EventRenderer.render(name: name, data: data)
    #expect(err.isEmpty && out.hasPrefix("t  operation.failed      vm vm-1  error=X") && !out.contains("\u{1b}"), "\(out)")
    #expect(EventRenderer.parse(Data(": heartbeat".utf8)) == nil)
    // W08D2 and W08D3: the grants' digest, shortened; a denial's label.
    // C29: local time, the VM's short ID, the facts; IDs in --json.
    let utc = TimeZone(identifier: "UTC")!
    let digest = "sha256:" + String(repeating: "ab", count: 32)
    #expect(EventRenderer.render(name: "spec.updated", data: [
        "sequence": 9, "recordedAt": "2026-11-05T04:51:15.760Z", "vmId": "7403ead9-be14-44d9-8536-5acf057faca1",
        "operationId": "op-1", "transition": "grants-changed", "grantDigest": digest, "count": 2,
    ], timeZone: utc).stdout
        == "2026-11-05 04:51:15  spec.updated          vm 7403ead9  transition=grants-changed count=2 grants=sha256:abababababab…\n")
    #expect(EventRenderer.render(name: "flow.denied", data: [
        "sequence": 10, "recordedAt": "2026-11-05T04:52:49Z", "vmId": "7403ead9-be14-44d9-8536-5acf057faca1", "runId": "run-1",
        "transition": "tcp.22.prohibited-prefix", "count": 3,
    ], timeZone: TimeZone(identifier: "Asia/Tokyo")!).stdout
        == "2026-11-05 13:52:49  flow.denied           vm 7403ead9  denied=tcp.22.prohibited-prefix count=3\n")
    // C32: an execution's status is named; network.attached's digest is the network policy's.
    #expect(EventRenderer.render(name: "execution.terminal", data: [
        "recordedAt": "2026-11-05T04:51:15Z", "vmId": "7403ead9-be14", "transition": "exited", "count": 3,
    ], timeZone: utc).stdout == "2026-11-05 04:51:15  execution.terminal    vm 7403ead9  transition=exited exit=3\n")
    #expect(EventRenderer.render(name: "execution.terminal", data: [
        "recordedAt": "2026-11-05T04:51:15Z", "transition": "signaled", "count": 15,
    ], timeZone: utc).stdout.hasSuffix("transition=signaled signal=15\n"))
    #expect(EventRenderer.render(name: "network.attached", data: [
        "recordedAt": "2026-11-05T04:51:15Z", "count": 0, "grantDigest": digest,
    ], timeZone: utc).stdout.hasSuffix("count=0 network=sha256:abababababab…\n"))
    #expect(EventRenderer.render(name: "manager.started", data: [:], timeZone: utc).stdout == "-  manager.started\n")
    let gap = try #require(EventRenderer.parse(Data("event: event-gap\ndata: {\"from\":2,\"firstAvailable\":9}".utf8)))
    #expect(EventRenderer.render(name: gap.name, data: gap.data).stderr == "[event gap: from 2, first available 9]\n")
    #expect(try CLIArguments.parse(["events", "--vm", "box", "--follow"]).vm == "box")
    #expect(throws: CLIUsageError.self) { _ = try CLIArguments.parse(["list", "--vm", "box"]) }
}

// W08C finding: `koala logs <id> --run <run>` must work after a disposable VM
// is deleted; only a canonical VM ID (never a name) can address it then.
@Test func deletedVMLogsAreAddressedOnlyByCanonicalID() {
    #expect(LogTarget.isVMID("5ed0549a-a980-4538-8bed-09151cb12301"))
    #expect(!LogTarget.isVMID("5ED0549A-A980-4538-8BED-09151CB12301"))
    #expect(!LogTarget.isVMID("noisy-job"))
    #expect(!LogTarget.isVMID("5ed0549a-a980-4538-8bed-09151cb1230"))
}

// C17 (private issue #22): a service error reads as its reason, never as the
// enum's debug form.
@Test func serviceErrorsReadAsTheirReason() {
    let cases: [(ServiceControlError, String, String)] = [
        (.notInstalled("no /x/dev.koala.manager.plist"), "notInstalled", "no /x/dev.koala.manager.plist"),
        (.untrusted("the job plist is unreadable"), "untrusted", "the job plist is unreadable"),
        (.launchd("terminate failed: boom"), "launchd", "terminate failed: boom"),
    ]
    for (error, kind, reason) in cases {
        #expect(error.kind == kind && error.reason == reason)
        #expect("\(error)" == reason && String(describing: error) == reason)
        #expect("\(error as Error)" == reason)
    }
}

@Test func theInstallationReportCarriesThePlainReasonAndKind() throws {
    #if canImport(Darwin)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("koala-c17-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let missing = directory.appendingPathComponent("dev.koala.manager.plist")
    let controller = KoalaServiceController(plist: missing, expectedIdentifier: "dev.koala.manager",
                                            launchctl: { _ in (0, "") })
    let expected = "no \(missing.path)"
    #else
    // L06F2: the systemd controller reports a missing unit the same way.
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent("koala-c17-\(UUID().uuidString)/koala-manager.service")
    let controller = KoalaServiceController(unit: missing, systemctl: { _ in (0, "") })
    let expected = "no \(missing.path)"
    #endif
    let report = ServiceInstallationReport.make { try controller.verify() }
    #expect(report.count == 3 && report["verified"] as? Bool == false)
    #expect(report["kind"] as? String == "notInstalled")
    #expect(report["reason"] as? String == expected)
    #expect(InspectRenderer.systemInfo(["installation": report, "manager": NSNull()]) == [
        "koala", "  install    unverified (\(expected))", "  manager    not reachable",
    ])

    let untrusted = ServiceInstallationReport.make { throw ServiceControlError.untrusted("the job plist is unreadable") }
    #expect(untrusted["kind"] as? String == "untrusted" && untrusted["reason"] as? String == "the job plist is unreadable")

    struct Other: Error, CustomStringConvertible { var description: String { "something else" } }
    let other = ServiceInstallationReport.make { throw Other() }
    #expect(other["kind"] as? String == "other" && other["reason"] as? String == "something else")

    // A verified installation's object is unchanged: no kind, no reason.
    let verified = ServiceInstallationReport.make {
        KoalaServiceInstallation(executable: "/x/koala-manager", configuration: "/x/manager.json")
    }
    #expect(verified.count == 3 && verified["verified"] as? Bool == true)
    #expect(verified["executable"] as? String == "/x/koala-manager"
            && verified["configuration"] as? String == "/x/manager.json")
}
