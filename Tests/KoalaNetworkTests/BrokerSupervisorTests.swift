import KoalaSystem
import Foundation
import Testing
@_spi(Testing) @testable import KoalaNetwork

// S04A2B3b: the broker supervisor when its broker dies. A stand-in broker
// speaks the real control protocol (4-byte length + JSON on FD 3, a channel
// passed with an attach), logs every op to the audit descriptor (FD 4), and
// dies once at an op when a trigger file `die-on-OP` exists in its directory.

private func standIn(_ root: URL) throws -> URL {
    let script = root.appendingPathComponent("koala-broker")
    try Data("""
    #!/usr/bin/python3
    import json, os, socket, struct, sys
    STATE = \(String(reflecting: root.path))
    control = socket.socket(fileno=3)
    audit = os.fdopen(4, "a", buffering=1)

    def exact(count):
        data = b""
        while len(data) < count:
            chunk = control.recv(count - len(data))
            if not chunk:
                sys.exit(0)
            data += chunk
        return data

    while True:
        header, fds, _, _ = socket.recv_fds(control, 4, 1)
        if not header:
            sys.exit(0)
        if len(header) < 4:
            header += exact(4 - len(header))
        (length,) = struct.unpack(">I", header)
        body = json.loads(exact(length)) if length else {}
        for fd in fds:
            os.close(fd)
        op = body.get("op")
        audit.write(json.dumps({"pid": os.getpid(), "op": op, "run": body.get("run"),
                                "reattach": bool(body.get("reattach"))}) + "\\n")
        trigger = os.path.join(STATE, "die-on-" + str(op) + ("-reattach" if body.get("reattach") else ""))
        if os.path.exists(trigger):
            os.unlink(trigger)
            os._exit(9)
        if op == "attach" and os.path.exists(os.path.join(STATE, "refuse")):
            reply = {"ok": False, "code": "policy_unknown", "policy": "p"}
        elif op == "attach":
            reply = {"ok": True, "environment": {}}
        else:
            reply = {"ok": True}
        data = json.dumps(reply).encode()
        control.sendall(struct.pack(">I", len(data)) + data)

    """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    return script
}

private struct Rig {
    let root: URL
    let supervisor: BrokerSupervisor

    init(_ name: String) throws {
        root = URL(fileURLWithPath: "/tmp/kbs-\(name)-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("policies"),
                                                withIntermediateDirectories: true)
        supervisor = BrokerSupervisor(
            configuration: BrokerHostConfiguration(
                helper: try standIn(root).path, policies: root.appendingPathComponent("policies").path,
                audit: root.appendingPathComponent("audit.jsonl").path,
                diagnostics: root.appendingPathComponent("broker.log").path),
            verify: { _ in }, confineSpawn: false)  // a python stand-in (L04B4)
    }

    func trigger(_ name: String) { FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: nil) }

    /// Every op the stand-in brokers received, in order.
    func audit() -> [(pid: Int32, op: String, run: String?, reattach: Bool)] {
        let text = (try? String(contentsOf: root.appendingPathComponent("audit.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let pid = object["pid"] as? Int, let op = object["op"] as? String else { return nil }
            return (Int32(pid), op, object["run"] as? String, object["reattach"] as? Bool ?? false)
        }
    }

    func remove() async {
        await supervisor.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

private let grant = NetworkBrokerGrant(
    name: "openai", dnsName: "openai.broker.koala.internal", guestAddress: "10.0.2.3", policy: "p", limits: [:])

/// Waits for PID to exit without reaping it (a zombie still counts as gone).
private func waitGone(_ pid: pid_t) async throws {
    for _ in 0..<100 {
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        if size <= 0 || info.pbi_status == UInt32(SZOMB) { return }
        #else
        // L01B4: Linux reports the state after the command name in /proc.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return }
        if stat[close...].dropFirst(2).first == "Z" { return }
        #endif
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Test func aBrokerRestartedByAStatusCallServesTheLiveRunsAgain() async throws {
    let rig = try Rig("restart"); defer { Task { await rig.remove() } }
    _ = try await rig.supervisor.attach(vmID: "vm-a", runID: "run-a", grants: [grant])
    let first = await rig.supervisor.pidForTesting
    #expect(first > 0)
    kill(first, SIGKILL)
    try await waitGone(first)
    // A status call (or a new run's attach) restarts the broker first.
    _ = try await rig.supervisor.passthrough(json: Data(#"{"op":"status"}"#.utf8))
    let second = await rig.supervisor.pidForTesting
    #expect(second > 0 && second != first)
    #expect(rig.audit().contains { $0.pid == second && $0.op == "attach" && $0.run == "run-a" && $0.reattach },
            "\(rig.audit())")
}

@Test func aBrokerThatDiesMidRequestIsReapedNotLeftAZombie() async throws {
    let rig = try Rig("reap"); defer { Task { await rig.remove() } }
    _ = try await rig.supervisor.attach(vmID: "vm-a", runID: "run-a", grants: [grant])
    let first = await rig.supervisor.pidForTesting
    rig.trigger("die-on-status")
    await #expect(throws: BrokerHostError.self) { _ = try await rig.supervisor.passthrough(json: Data(#"{"op":"status"}"#.utf8)) }
    #expect(await rig.supervisor.pidForTesting == 0)
    var status: Int32 = 0
    let reaped = waitpid(first, &status, WNOHANG) == -1 && errno == ECHILD
    #expect(reaped, "the dead broker \(first) was not reaped")
}

@Test func aBrokerThatDiesDuringAnAttachIsRetriedOnceAndARefusalIsNot() async throws {
    let rig = try Rig("attach"); defer { Task { await rig.remove() } }
    _ = try await rig.supervisor.attach(vmID: "vm-a", runID: "run-a", grants: [grant])
    rig.trigger("die-on-attach")
    _ = try await rig.supervisor.attach(vmID: "vm-b", runID: "run-b", grants: [grant])
    let attempts = rig.audit().filter { $0.op == "attach" && $0.run == "run-b" && !$0.reattach }
    #expect(attempts.count == 2 && Set(attempts.map(\.pid)).count == 2, "\(attempts)")
    // The fresh broker serves run-a again too.
    let current = await rig.supervisor.pidForTesting
    #expect(rig.audit().contains { $0.pid == current && $0.run == "run-a" && $0.reattach })
    // A refusal is an answer: tried once, and the run is not attached.
    rig.trigger("refuse")
    await #expect(throws: BrokerHostError.self) {
        _ = try await rig.supervisor.attach(vmID: "vm-c", runID: "run-c", grants: [grant])
    }
    #expect(rig.audit().filter { $0.op == "attach" && $0.run == "run-c" }.count == 1)
}
