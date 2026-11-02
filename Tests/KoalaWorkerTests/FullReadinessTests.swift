import Foundation
import Testing
@_spi(Testing) @testable import KoalaWorker
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// C21 (#282): the full profile's readiness script, run by bash with
/// stand-in `systemctl` and `journalctl`, under a root of its own.
private struct ReadinessGuest {
    let root: URL

    init(dockerSocket: Bool = true) throws {
        // Short, so a socket path fits sun_path on both hosts.
        root = URL(fileURLWithPath: "/tmp/kr-\(UUID().uuidString.prefix(8))")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("run"), withIntermediateDirectories: true)
        try Self.script(bin.appendingPathComponent("systemctl"), """
            #!/bin/sh
            case "$1" in
              is-system-running) echo "$STUB_STATE"; [ "$STUB_STATE" = running ] ;;
              is-failed) for u in $STUB_FAILED; do [ "$u" = "$3" ] && exit 0; done; exit 1 ;;
              show) echo exit-code ;;
              is-active) echo inactive; exit 3 ;;
              list-units) for u in $STUB_FAILED; do echo "$u loaded failed failed A unit"; done ;;
            esac
            """)
        // With STUB_EARLY set, the unit failed before journald started: `-u`
        // finds nothing, and the boot's journal names it.
        try Self.script(bin.appendingPathComponent("journalctl"), """
            #!/bin/sh
            case " $* " in
              *" -u "*) [ -n "$STUB_EARLY" ] || printf 'Starting the unit\\nbind: address in use\\n' ;;
              *) printf 'Starting %s\\nan unrelated line\\n%s: Control process exited, status=1/FAILURE\\n' \\
                   "$STUB_FAILED" "$STUB_FAILED" ;;
            esac
            """)
        if dockerSocket { try Self.bindSocket(root.appendingPathComponent("run/docker.sock").path) }
    }

    func run(state: String, failed: [String] = [], early: Bool = false) throws -> (Int32, Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", WorkerBackendChecks.fullReadinessScript]
        process.environment = [
            "PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin",
            "KOALA_READINESS_ROOT": root.path,
            "STUB_STATE": state, "STUB_FAILED": failed.joined(separator: " "),
            "STUB_EARLY": early ? "1" : "",
        ]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    func readiness(
        state: String, failed: [String] = [], early: Bool = false
    ) throws -> WorkerBackendChecks.FullReadiness {
        let (status, data) = try run(state: state, failed: failed, early: early)
        return WorkerBackendChecks.fullReadiness(exitCode: status, output: data)
    }

    var marker: URL { root.appendingPathComponent("var/lib/koala/runtime-persistence-v1") }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static func script(_ url: URL, _ text: String) throws {
        try Data((text + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private static func bindSocket(_ path: String) throws {
        #if canImport(Darwin)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

@Test func aRunningGuestIsReadyAndKeepsItsMarker() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    #expect(try guest.run(state: "running") == (0, Data()))
    #expect(try String(contentsOf: guest.marker, encoding: .utf8) == "koala-runtime-persistence-v1")
}

/// C23 (#284): with /.dockerenv, the guest's systemd skips its shutdown sync.
@Test func theReadinessCheckRemovesDockerenvAndStaysReady() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    let dockerenv = guest.root.appendingPathComponent(".dockerenv")
    try Data().write(to: dockerenv)
    #expect(try guest.run(state: "running") == (0, Data()))
    #expect(!FileManager.default.fileExists(atPath: dockerenv.path))
    // Absent already: still ready.
    #expect(try guest.run(state: "running") == (0, Data()))
}

@Test func aDegradedGuestIsReadyWhenNoUnitOfKoalasFailed() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    #expect(try guest.readiness(state: "degraded", failed: ["motd-news.service", "apt-daily.service"])
        == .ready(degradedUnits: "motd-news.service apt-daily.service"))
}

@Test func aFailedUnitOfKoalasFailsTheBootAndSaysWhy() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    for unit in ["koala-host-exec.service", "koala-guest-agent.service", "koala-network.service"] {
        #expect(try guest.readiness(state: "degraded", failed: ["motd-news.service", unit]) == .notReady(
            reason: "Koala's guest unit \(unit) failed (exit-code): Starting the unit bind: address in use"))
    }
}

/// C23: a unit that failed before journald started has no `-u` lines; the
/// boot's journal lines that name it say why.
@Test func aKoalaUnitThatFailedBeforeTheJournalStillSaysWhy() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    #expect(try guest.readiness(state: "degraded", failed: ["koala-network.service"], early: true) == .notReady(
        reason: "Koala's guest unit koala-network.service failed (exit-code): Starting koala-network.service "
            + "koala-network.service: Control process exited, status=1/FAILURE"))
}

@Test func aGuestNotRunningOrDegradedFailsTheBoot() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    #expect(try guest.readiness(state: "maintenance")
        == .notReady(reason: "the guest's system state is maintenance"))
    #expect(try guest.readiness(state: "")
        == .notReady(reason: "the guest's system state is unknown"))
}

@Test func aMissingDockerSocketFailsTheBoot() throws {
    let guest = try ReadinessGuest(dockerSocket: false)
    defer { guest.remove() }
    #expect(try guest.readiness(state: "running") == .notReady(
        reason: "Docker's socket /run/docker.sock is missing (docker.service inactive)"))
}

@Test func aMarkerWithOtherTextFailsTheBoot() throws {
    let guest = try ReadinessGuest()
    defer { guest.remove() }
    try FileManager.default.createDirectory(
        at: guest.marker.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("other".utf8).write(to: guest.marker)
    let (status, data) = try guest.run(state: "running")
    #expect(status == 6)
    #expect(String(decoding: data, as: UTF8.self).hasPrefix("the guest's persistence marker "))
}

@Test func theReadinessOutputIsBoundedAndPlain() {
    #expect(WorkerBackendChecks.fullReadiness(exitCode: 69, output: Data())
        == .notReady(reason: "Koala's guest unit koala-host-exec.service isn't answering"))
    #expect(WorkerBackendChecks.fullReadiness(exitCode: 1, output: Data())
        == .notReady(reason: "the guest's readiness check exited 1 without a reason"))
    #expect(WorkerBackendChecks.fullReadiness(exitCode: 4, output: Data("a\u{1b}[2Jb\n".utf8))
        == .notReady(reason: "a [2Jb"))
    guard case .notReady(let long) = WorkerBackendChecks.fullReadiness(
        exitCode: 4, output: Data(String(repeating: "é", count: 1000).utf8)) else {
        Issue.record("not a reason"); return
    }
    #expect(long.utf8.count <= 900)
    #expect(WorkerBackendChecks.fullReadiness(exitCode: 0, output: Data("degraded: \n".utf8))
        == .ready(degradedUnits: "unknown"))
    #expect(WorkerBackendChecks.fullReadiness(exitCode: 0, output: Data())
        == .ready(degradedUnits: nil))
}
