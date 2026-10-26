// L10B: the package's koala-confine as the manager's route to namespaces.
// Only a root-owned copy that no one else can write, speaking this build's
// profile language, is taken; spawnConfined then starts the program through
// it, as its namespaces' PID 1 and still confined, and isConfinedChild looks
// past it. koala-confine reads the new profile rules, starts a program in
// namespaces with no supervisor, and keeps no capability in a supervisor's.
// The gateway tests need it installed at Namespaces.packageConfine and the
// host to allow it namespaces (root in a privileged container, or Koala's
// AppArmor profile loaded).
#if os(Linux)
import Foundation
import Glibc
import KoalaSystem
import Testing

private func products(_ name: String) throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private struct Run { let status: Int32; let output: String; let error: String }

private func run(_ program: String, _ arguments: [String]) throws -> Run {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let output = Pipe(), error = Pipe()
    process.standardOutput = output; process.standardError = error
    try process.run(); process.waitUntilExit()
    return Run(status: process.terminationStatus,
               output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
               error: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

private func scratch() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/kgw-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

private func baseLines(_ extra: [String] = []) throws -> [String] {
    programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
        + ["rx \(try products("KoalaConfinementProbe"))", "ro /proc"] + extra
        + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }
}

private let namespacesHere = landlockABI() >= 6 && Namespaces.decide(gateway: "/nonexistent") == .inProcess
private let gatewayInstalled = landlockABI() >= 6 && Namespaces.gatewayRefusal(Namespaces.packageConfine) == nil

@Suite(.serialized)
struct NamespaceGatewayTests {
    @Test func koalaConfineReadsTheNewRulesAndItsProtocol() throws {
        let confine = try products("koala-confine")
        #expect(try run(confine, ["--protocol"]).output == "2\n")
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        for bad in ["tcp-port 0", "tcp-port 70000", "tcp-port x", "landlock-abi 5"] {
            let file = root.appendingPathComponent("bad.profile")
            try (try baseLines([bad]).joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
            let refused = try run(confine, ["--profile", file.path, "--", try products("KoalaConfinementProbe"), "exit", "0"])
            #expect(refused.status == 70, "\(bad): \(refused)")
        }
        let both = root.appendingPathComponent("both.profile")
        try (try baseLines(["tcp-port 443", "tcp-unhandled"]).joined(separator: "\n") + "\n")
            .write(to: both, atomically: true, encoding: .utf8)
        #expect(try run(confine, ["--profile", both.path, "--", try products("KoalaConfinementProbe"), "exit", "0"]).status == 70)
    }

    /// The profile rules spawnConfined's own confinement maps to, through a
    /// descriptor: deny-unix-connect holds, and the descriptor is closed.
    @Test(.enabled(if: landlockABI() >= 6, "needs Landlock ABI 6"))
    func aConfinementBecomesAProfileOnADescriptor() throws {
        var confinement = Confinement(paths: programLoadingPaths() + [(try products("KoalaConfinementProbe"), .readExecute)],
                                      tcpConnectPorts: nil, syscalls: allSyscallNames().filter { $0 != "getcpu" },
                                      procfsRead: true)
        confinement.denyUnixConnect = true
        let text = try #require(confinement.koalaConfineProfile())
        #expect(text.contains("\ntcp-unhandled\n") && text.contains("\ndeny-unix-connect\n") && text.contains("\nro /proc\n"))
        var channel: [Int32] = [-1, -1]
        try #require(pipe(&channel) == 0)
        _ = Array(text.utf8).withUnsafeBytes { write(channel[1], $0.baseAddress, $0.count) }
        close(channel[1])
        var out: [Int32] = [-1, -1]
        _ = pipe(&out)
        let values = [try products("koala-confine"), "--profile-fd", "7", "--", try products("KoalaConfinementProbe"),
                      "socketpair", "dgram"]
        let argv = values.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        try #require(spawnMapped(values[0], argv, [nil], map: [(out[1], 1), (2, 2), (channel[0], 7)], pid: &pid) == 0)
        close(out[1]); close(channel[0])
        let output = FileHandle(fileDescriptor: out[0], closeOnDealloc: true).readDataToEndOfFile()
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        #expect(String(decoding: output, as: UTF8.self) == "errno \(EACCES)\n")
    }

    @Test func onlyARootOwnedCopyNoOneElseCanWriteIsTheGateway() throws {
        #expect(Namespaces.gatewayRefusal("/nonexistent/koala-confine") == "not installed")
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("koala-confine")
        try FileManager.default.copyItem(atPath: try products("koala-confine"), toPath: copy.path)
        // /tmp is writable by everyone, and (unless root) the copy is the user's.
        #expect(Namespaces.gatewayRefusal(copy.path)?.contains("is not owned by root, or others can write it") == true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: copy.path)
        #expect(Namespaces.gatewayRefusal(link.path) == "not a regular file")
    }

    /// koala-confine with `namespaces` and no unix-connect: the program is the
    /// namespaces' PID 1, confined, with only itself in its /proc.
    @Test(.enabled(if: namespacesHere || gatewayInstalled, "needs user namespaces for koala-confine"))
    func koalaConfineStartsAnUnsupervisedProgramInItsNamespaces() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("ns.profile")
        try (try baseLines(["namespaces"]).joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        let confine = gatewayInstalled ? Namespaces.packageConfine : try products("koala-confine")
        let ran = try run(confine, ["--profile", file.path, "--", try products("KoalaConfinementProbe"),
                                    "namespace-state", NSHomeDirectory()])
        #expect(ran.status == 0 && ran.output.hasPrefix("pid=1 processes=1 ") && ran.output.hasSuffix("confined=yes\n"),
                "\(ran)")
    }

    /// The supervisor inside a supervised program's namespaces (PID 1 there)
    /// keeps no capability once it has made its mounts.
    @Test(.enabled(if: (namespacesHere || gatewayInstalled) && pidfdGetfdAvailable(),
                   "needs user namespaces for koala-confine and pidfd_getfd"))
    func theSupervisorInTheNamespacesKeepsNoCapability() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sup.profile")
        try (try baseLines(["namespaces", "unix-connect \(root.path)"]).joined(separator: "\n") + "\n")
            .write(to: file, atomically: true, encoding: .utf8)
        let confine = gatewayInstalled ? Namespaces.packageConfine : try products("koala-confine")
        let ran = try run(confine, ["--profile", file.path, "--", try products("KoalaConfinementProbe"), "pid1-caps"])
        #expect(ran.status == 0 && ran.output == "0000000000000000\n", "\(ran)")
    }

    /// With the gateway installed, spawnConfined's namespaces go through it:
    /// the program is PID 1 and confined, and the caller's check passes on
    /// koala-confine's PID by looking at its child.
    @Test(.enabled(if: gatewayInstalled, "needs the package's koala-confine at /usr/lib/koala/libexec/koala"))
    func spawnConfinedGoesThroughTheGateway() throws {
        #expect(Namespaces.route == .gateway(Namespaces.packageConfine))
        let probe = try products("KoalaConfinementProbe")
        var confinement = Confinement(paths: programLoadingPaths() + [(probe, .readExecute)], tcpConnectPorts: [],
                                      syscalls: allSyscallNames().filter { $0 != "getcpu" }, procfsRead: true)
        confinement.namespaces = .privateProc
        var out: [Int32] = [-1, -1]
        _ = pipe(&out)
        let values = [probe, "wait-term"]
        let argv = values.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        try #require(spawnConfined(probe, argv, [nil], map: [(out[1], 1), (2, 2)], confinement: confinement, pid: &pid) == 0)
        close(out[1])
        var ready = [UInt8](repeating: 0, count: 6)
        #expect(read(out[0], &ready, 6) == 6)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) == Namespaces.packageConfine)
        #expect(isConfinedChild(pid: pid))
        kill(pid, SIGTERM)  // forwarded; the probe exits 9
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        close(out[0])
        #expect((status & 0x7f) == 0 && (status >> 8) & 0xff == 9, "status \(status)")
    }
}
#endif
