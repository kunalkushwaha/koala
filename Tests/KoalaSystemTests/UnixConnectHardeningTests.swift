// L10A: the connect supervisor resolves a path beneath its directory with no
// symlink; denyUnixConnect leaves a program no Unix socket to connect; no
// Koala filter lets a program make nested namespaces; koala-confine refuses
// to supervise under a seccomp listener that is not Koala's, and still nests
// under Koala's own.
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

/// A listening Unix socket at `path`.
private func listener(_ path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in path.utf8.enumerated() { buffer[index] = byte }
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(fd, 8) == 0 else { throw POSIXError(.EIO) }
    return fd
}

private struct Run { let status: Int32; let output: String; let error: String }

/// Runs `program arguments` (a Process: unconfined) and waits for it.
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

/// Writes `lines` as a koala-confine profile in `directory` and returns its
/// path (in the allowed directory: a nested koala-confine must read it).
private func profile(_ lines: [String], named name: String, in directory: URL) throws -> String {
    let file = directory.appendingPathComponent(name)
    try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    return file.path
}

/// `spawnConfined` with stdout and stderr captured, waited for.
private func spawn(_ program: String, _ arguments: [String], _ confinement: Confinement) -> (started: Int32, output: String) {
    var out: [Int32] = [0, 0]
    _ = pipe(&out)
    let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let started = spawnConfined(program, argv, envp, map: [(out[1], 1), (2, 2)], confinement: confinement, pid: &pid)
    close(out[1])
    var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while true { let n = read(out[0], &buffer, buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
    close(out[0])
    var status: Int32 = 0
    if started == 0 { waitpid(pid, &status, 0) }
    return (started, String(decoding: data, as: UTF8.self))
}

/// A scratch tree: `allowed/s` and `outside/s` listening, and the probe's profile lines.
private struct Tree {
    let root: URL, allowed: URL, outside: URL
    let sockets: [Int32]

    init() throws {
        root = URL(fileURLWithPath: "/tmp/kuh-\(UUID().uuidString.prefix(8).lowercased())")
        allowed = root.appendingPathComponent("allowed")
        outside = root.appendingPathComponent("outside")
        for url in [root, allowed, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        sockets = [try listener(allowed.appendingPathComponent("s").path), try listener(outside.appendingPathComponent("s").path)]
    }

    func close() {
        sockets.forEach { _ = Glibc.close($0) }
        try? FileManager.default.removeItem(at: root)
    }

    func lines(extra: [String] = []) throws -> [String] {
        programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
            + ["rx \(try products("KoalaConfinementProbe"))", "rx \(try products("koala-confine"))", "ro /proc",
               "rw \(allowed.path)", "rw \(outside.path)", "unix-connect \(allowed.path)"]
            + extra + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }
    }
}

private let supervisionAvailable = landlockABI() >= 6 && pidfdGetfdAvailable()

@Suite(.serialized)
struct UnixConnectHardeningTests {
    @Test(.enabled(if: supervisionAvailable, "needs Landlock ABI 6 and pidfd_getfd"))
    func symlinksBeneathASupervisedDirectoryAreRefused() throws {
        let tree = try Tree()
        defer { tree.close() }
        let allowed = tree.allowed.path
        #expect(symlink(tree.outside.appendingPathComponent("s").path, "\(allowed)/link") == 0)
        #expect(symlink(tree.outside.path, "\(allowed)/dir") == 0)
        #expect(symlink("s", "\(allowed)/inner") == 0)
        try "not a socket".write(toFile: "\(allowed)/file", atomically: true, encoding: .utf8)
        let file = try profile(try tree.lines(), named: "probe.profile", in: tree.allowed)
        let confine = try products("koala-confine"), probe = try products("KoalaConfinementProbe")
        let each = try run(confine, ["--profile", file, "--", probe, "connect-unix-each",
                                     "\(allowed)/s", "\(allowed)/link", "\(allowed)/dir/s", "\(allowed)/inner",
                                     "\(allowed)/file", "\(allowed)/missing"])
        #expect(each.output == "connected\nerrno \(EACCES)\nerrno \(EACCES)\nerrno \(EACCES)\nerrno \(ECONNREFUSED)\nerrno \(ENOENT)\n",
                "\(each)")
        #expect(each.error.contains("refused connect to \(allowed)/link: a symlink in the path"), "\(each)")
        // A descendant's connect goes through the same resolution.
        let child = try run(confine, ["--profile", file, "--", probe, "child-connect-unix", "\(allowed)/link"])
        #expect(child.output == "errno \(EACCES)\n", "\(child)")
    }

    @Test(.enabled(if: landlockABI() >= 6, "needs Landlock ABI 6"))
    func denyUnixConnectLeavesNoUnixSocketToConnect() throws {
        let tree = try Tree()
        defer { tree.close() }
        let probe = try products("KoalaConfinementProbe")
        var confinement = Confinement(paths: programLoadingPaths() + [(probe, .readExecute)], tcpConnectPorts: nil,
                                      syscalls: allSyscallNames().filter { $0 != "getcpu" }, procfsRead: true)
        let target = tree.outside.appendingPathComponent("s").path
        // Without the flag, Landlock (which grants nothing here) does not stop the connect.
        #expect(spawn(probe, ["connect-unix", target], confinement).output == "connected\n")
        confinement.denyUnixConnect = true
        #expect(spawn(probe, ["connect-unix", target], confinement).output == "errno \(EACCES)\n")
        #expect(spawn(probe, ["socketpair", "stream"], confinement).output == "ok\n")
        #expect(spawn(probe, ["socketpair", "dgram"], confinement).output == "errno \(EACCES)\n")
    }

    @Test(.enabled(if: landlockABI() >= 6, "needs Landlock ABI 6"))
    func noKoalaFilterAllowsNestedNamespaces() throws {
        let probe = try products("KoalaConfinementProbe")
        let confinement = Confinement(paths: programLoadingPaths() + [(probe, .readExecute)], tcpConnectPorts: nil,
                                      syscalls: allSyscallNames().filter { $0 != "getcpu" }, procfsRead: true)
        let ran = spawn(probe, ["nested-namespaces"], confinement)
        #expect(ran.started == 0)
        #expect(ran.output == "unshare=\(EPERM) clone=\(EPERM) setns=\(EPERM) clone3=\(ENOSYS) thread=ok child=ok\n", "\(ran)")
        // A list learned with clone3 and without clone (virtiofsd's): glibc's
        // fallback to clone is allowed in its place, so threads still start.
        var learnedWithClone3 = confinement
        learnedWithClone3.syscalls.removeAll { $0 == "clone" }
        let fallback = spawn(probe, ["nested-namespaces"], learnedWithClone3)
        #expect(fallback.output == "unshare=\(EPERM) clone=\(EPERM) setns=\(EPERM) clone3=\(ENOSYS) thread=ok child=ok\n",
                "\(fallback)")
    }

    @Test(.enabled(if: supervisionAvailable, "needs Landlock ABI 6 and pidfd_getfd"))
    func supervisionIsRefusedUnderAForeignListenerAndNestsUnderKoalas() throws {
        let tree = try Tree()
        defer { tree.close() }
        let file = try profile(try tree.lines(), named: "probe.profile", in: tree.allowed)
        let confine = try products("koala-confine"), probe = try products("KoalaConfinementProbe")
        let inside = tree.allowed.appendingPathComponent("s").path, outside = tree.outside.appendingPathComponent("s").path
        let foreign = try run(probe, ["foreign-listener", confine, "--profile", file, "--", probe, "connect-unix", inside])
        #expect(foreign.status == 70 && foreign.output.isEmpty, "\(foreign)")
        #expect(foreign.error.contains("an outer seccomp listener that is not Koala's"), "\(foreign)")
        // koala-confine inside Koala's supervision (the worker's hypervisors):
        // it runs, and the outer supervisor decides its program's connects.
        for (path, expected) in [(inside, "connected\n"), (outside, "errno \(EACCES)\n")] {
            let nested = try run(confine, ["--profile", file, "--", confine, "--profile", file, "--", probe, "connect-unix", path])
            #expect(nested.status == 0 && nested.output == expected, "\(nested)")
        }
    }
}
#endif
