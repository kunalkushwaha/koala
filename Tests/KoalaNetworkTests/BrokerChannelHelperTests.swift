// L08D3: B01A2A's helper probe (scripts/b01a2a_helper_probe.py) on Linux. The
// production koala-net, started as the provider starts it here (its
// descriptor map, spawnConfined with NetworkHelperProfile), given the probe's
// activation with and without broker grants: brokers plus an inherited
// descriptor 5 of the broker channel's type -> ready, confined; brokers
// without descriptor 5 -> a `closed` start failure, exit 1, never a crash; no
// brokers -> ready, confined. The channel is a sequenced-packet pair on Linux
// (NetworkHelper's contract.BrokerChannelSocketType, L01A), where the Mac's is
// a datagram pair; a datagram descriptor 5 is refused here, as a fourth case.
// With B01A2A_PROBE_OUT set, the cases are written to
// helper-probe.json in the probe's format, for B01A2A's own validator
// (scripts/test-b01a2a-linux.sh); `sandboxed` is isConfinedChild, Linux's
// counterpart of the Mac's sandbox_check.
#if os(Linux)
import Foundation
import KoalaSystem
import Testing
@testable import KoalaNetwork

private let helperPath = ProcessInfo.processInfo.environment["KOALA_NET_HELPER"]
private let helperBuilt = helperPath.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false

/// The probe's activation, byte for byte in content.
private func activation(brokers: Bool) -> String {
    var descriptors = #""packet-socket":3,"network-lifecycle":4"#
    var extra = ""
    if brokers {
        descriptors += #","broker-channel":5"#
        extra = #","brokers":[{"name":"anthropic","guestAddress":"198.19.0.1"}]"#
    }
    return #"{"schemaVersion":2,"policySchemaVersion":2,"vmId":"vm-a2a","runId":"run-a2a","specGeneration":1,"#
        + #""routeRevision":1,"policyDigest":"sha256:"# + String(repeating: "3", count: 64) + #"","internet":false,"#
        + #""guest":{"ipv4":"192.168.127.2","mac":"5a:94:ef:e4:0c:ee"},"#
        + #""gateway":{"ipv4":"192.168.127.1","mac":"5a:94:ef:e4:0c:dd"},"#
        + #""prohibitedPrefixes":[],"protectedPrefixes":["198.19.0.0/16"],"hostPrefixes":[],"grants":[],"#
        + #""dns":{"maxAnswers":4,"queryTimeoutMilliseconds":3000,"maxConcurrentLookups":4},"aliases":[],"#
        + #""quotas":{"maxFlows":8,"maxPendingDials":2},"descriptors":{"# + descriptors + "}" + extra + "}\n"
}

private struct ProbeCase {
    let label: String
    let sandboxed: Int
    let firstEvent: String?
    let event: [String: Any]
    let exit: String
    let crashed: Bool

    var json: [String: Any] {
        ["case": label, "sandboxed": sandboxed, "firstEvent": firstEvent ?? NSNull(), "event": event,
         "exit": exit, "crashed": crashed]
    }
}

private func socketPair(_ type: Int32) throws -> (Int32, Int32) {
    var fds: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, type | Int32(SOCK_CLOEXEC.rawValue), 0, &fds) == 0)
    return (fds[0], fds[1])
}

private func run(_ label: String, brokers: Bool, giveFD5: Bool, channelType: Int32 = LibC.sequencedPacketSocket,
                 out: URL) throws -> ProbeCase {
    let helper = try #require(helperPath)
    let (packet, packetChild) = try socketPair(LibC.datagramSocket)
    let (life, lifeChild) = try socketPair(LibC.streamSocket)
    let (broker, brokerChild) = try socketPair(channelType)
    defer { [packet, life, broker].forEach { close($0) } }
    let name = label.split(separator: " ")[0].filter { $0.isLetter }
    let errURL = out.appendingPathComponent("helper-\(name)-\(giveFD5 ? 1 : 0)\(channelType == LibC.datagramSocket ? "-dgram" : "").stderr")
    let err = open(errURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
    let null = open("/dev/null", O_RDWR | O_CLOEXEC)
    try #require(err >= 0 && null >= 0)
    // The provider's map (DedicatedNetworkSessionProvider.spawn).
    var map: [(source: Int32, target: Int32)] = [(null, 0), (null, 1), (err, 2), (packetChild, 3), (lifeChild, 4)]
    if giveFD5 { map.append((brokerChild, 5)) }
    let words = [helper, "--production", "--packet-fd", "3", "--lifecycle-fd", "4"]
    let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let spawned = spawnConfined(helper, argv, [nil], map: map,
                                confinement: NetworkHelperProfile.profile(helper: helper), pid: &pid)
    [err, null, packetChild, lifeChild, brokerChild].forEach { close($0) }
    try #require(spawned == 0, "spawnConfined: \(spawned)")

    let message = Array(activation(brokers: brokers).utf8)
    _ = message.withUnsafeBytes { send(life, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(life, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var data = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while !data.contains(0x0A) {
        let count = recv(life, &buffer, buffer.count, 0)
        guard count > 0 else { break }
        data += buffer[0..<count]
    }
    let sandboxed = isConfinedChild(pid: pid) ? 1 : 0
    let first = data.split(separator: 0x0A, omittingEmptySubsequences: false).first.map { Data($0) } ?? Data()
    let event = (try? JSONSerialization.jsonObject(with: first) as? [String: Any]) ?? [:]
    shutdown(life, Int32(SHUT_RDWR))
    usleep(500_000)
    var status: Int32 = 0
    let how: String
    if waitpid(pid, &status, WNOHANG) == pid {
        // os.waitstatus_to_exitcode: the exit code, or minus the signal.
        how = "exit=\((status & 0x7f) == 0 ? (status >> 8) & 0xff : -(status & 0x7f))"
    } else {
        kill(pid, SIGTERM)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        how = "killed after test"
    }
    let crashed = ((try? String(contentsOf: errURL, encoding: .utf8)) ?? "").contains("fatal error")
    return ProbeCase(label: label, sandboxed: sandboxed, firstEvent: event["kind"] as? String,
                     event: event, exit: how, crashed: crashed)
}

@Suite(.serialized, .enabled(if: helperBuilt, "needs koala-net built (KOALA_NET_HELPER; scripts/check-linux.sh builds it)"))
struct BrokerChannelHelperTests {
    @Test func brokerChannelHelperProbe() throws {
        let requested = ProcessInfo.processInfo.environment["B01A2A_PROBE_OUT"]
        let out = requested.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: "/tmp/kb2a-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { if requested == nil { try? FileManager.default.removeItem(at: out) } }
        let cases = [
            try run("brokers + FD 5", brokers: true, giveFD5: true, out: out),
            try run("brokers, FD 5 missing", brokers: true, giveFD5: false, out: out),
            try run("no brokers (unchanged path)", brokers: false, giveFD5: false, out: out),
            try run("brokers + datagram FD 5 (not the channel's type)", brokers: true, giveFD5: true,
                    channelType: LibC.datagramSocket, out: out),
        ]
        for probe in cases {
            print("\(probe.label): confined=\(probe.sandboxed) first_event=\(probe.firstEvent ?? "none") "
                  + "\(probe.event["reason"] ?? "") \(String(describing: probe.event["error"] ?? "").prefix(90)) "
                  + "| \(probe.exit) crashed=\(probe.crashed)")
        }
        let json = try JSONSerialization.data(withJSONObject: cases.map(\.json), options: [.prettyPrinted, .sortedKeys])
        try json.write(to: out.appendingPathComponent("helper-probe.json"))
        // The suite's three checks (test-b01a2a.sh's validator).
        #expect(cases[0].firstEvent == "ready" && cases[0].sandboxed == 1 && !cases[0].crashed, "\(cases[0])")
        #expect(cases[1].firstEvent == "closed" && cases[1].exit == "exit=1" && !cases[1].crashed, "\(cases[1])")
        #expect(cases[2].firstEvent == "ready" && cases[2].sandboxed == 1, "\(cases[2])")
        // Linux only: the wrong socket type is a start failure, not a crash.
        #expect(cases[3].firstEvent == "closed" && cases[3].exit == "exit=1" && !cases[3].crashed, "\(cases[3])")
    }
}
#endif
