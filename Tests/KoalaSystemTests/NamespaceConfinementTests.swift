// L09F2/L09F3: a confined program in its own namespaces, against the real
// kernel: spawnConfined with `namespaces` (the broker, koala-net's session,
// the extractor) and koala-confine's `no-network` (the worker). Inside, the
// program is its PID namespace's first process and its /proc lists only
// itself; it keeps its uid; Landlock still confines it (and grants the private
// /proc); with no network it has only `lo`; the supervisor's connect checks
// work across the user namespace. Where the host refuses the namespaces (an
// unprivileged process on Ubuntu without Koala's AppArmor profile, or a
// container's seccomp profile), asking for them starts nothing.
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

private struct Ran { let started: Int32; let status: Int32; let out: String }

/// The probe started by spawnConfined under `confinement`, stdout captured.
private func spawnProbe(_ arguments: [String], _ confinement: Confinement) throws -> Ran {
    let probe = try products("KoalaConfinementProbe")
    var out: [Int32] = [0, 0]
    _ = pipe(&out)
    let null = open("/dev/null", O_RDWR)
    defer { close(null) }
    let argv: [UnsafeMutablePointer<CChar>?] = ([probe] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let started = spawnConfined(probe, argv, envp, map: [(null, 0), (out[1], 1), (null, 2)],
                                confinement: confinement, pid: &pid)
    close(out[1])
    let output = FileHandle(fileDescriptor: out[0], closeOnDealloc: true).readDataToEndOfFile()
    var status: Int32 = 0
    if started == 0 { waitpid(pid, &status, 0) }
    return Ran(started: started, status: (status >> 8) & 0xff, out: String(decoding: output, as: UTF8.self))
}

private func probeConfinement(_ mode: NamespaceMode) throws -> Confinement {
    var confinement = Confinement(paths: programLoadingPaths() + [(try products("KoalaConfinementProbe"), .readExecute)],
                                  tcpConnectPorts: [], syscalls: allSyscallNames().filter { $0 != "getcpu" },
                                  procfsRead: true)
    confinement.namespaces = mode
    return confinement
}

/// This process's network devices, as the probe lists them.
private func hostDevices() -> String {
    ((try? String(contentsOfFile: "/proc/net/dev", encoding: .utf8)) ?? "").split(separator: "\n").dropFirst(2)
        .compactMap { $0.split(separator: ":").first?.trimmingCharacters(in: .whitespaces) }.sorted()
        .joined(separator: ",")
}

private let deny = FileManager.default.homeDirectoryForCurrentUser.path

@Test(.enabled(if: landlockABI() >= 6 && Namespaces.available, "needs Landlock ABI 6 and user namespaces"))
func spawnConfinedGivesAPrivateProcAndKeepsTheNetwork() throws {
    let ran = try spawnProbe(["namespace-state", deny], try probeConfinement(.privateProc))
    #expect(ran.started == 0 && ran.status == 0, "\(ran)")
    #expect(ran.out == "pid=1 processes=1 uid=\(getuid()) netdevs=\(hostDevices()) confined=yes\n", "\(ran)")
}

@Test(.enabled(if: landlockABI() >= 6 && Namespaces.available, "needs Landlock ABI 6 and user namespaces"))
func spawnConfinedWithNoNetworkHasOnlyLoopback() throws {
    let ran = try spawnProbe(["namespace-state", deny], try probeConfinement(.privateNoNetwork))
    #expect(ran.started == 0 && ran.status == 0, "\(ran)")
    #expect(ran.out == "pid=1 processes=1 uid=\(getuid()) netdevs=lo confined=yes\n", "\(ran)")
}

@Test(.enabled(if: !Namespaces.available, "runs where the host refuses user namespaces"))
func askingForNamespacesTheHostRefusesStartsNothing() throws {
    let ran = try spawnProbe(["namespace-state", deny], try probeConfinement(.privateProc))
    #expect(ran.started != 0 && ran.out.isEmpty, "\(ran)")
}

// koala-confine, as the manager starts the worker: `no-network` with its
// supervised Unix connects.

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

private func confine(_ profile: [String], _ arguments: [String], in directory: URL) throws -> (status: Int32, out: String) {
    let file = directory.appendingPathComponent("probe.profile")
    try (profile.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try products("koala-confine"))
    process.arguments = ["--profile", file.path, "--", try products("KoalaConfinementProbe")] + arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

private func workerLikeProfile(allowed: URL, outside: URL) throws -> [String] {
    programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
        + ["rx \(try products("KoalaConfinementProbe"))", "ro /proc", "rw \(allowed.path)", "rw \(outside.path)",
           "unix-connect \(allowed.path)", "no-network"]
        + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }
}

@Test(.enabled(if: landlockABI() >= 6 && pidfdGetfdAvailable() && Namespaces.available,
               "needs Landlock ABI 6, pidfd_getfd and user namespaces"))
func koalaConfineStartsTheProgramInItsNamespacesUnderSupervision() throws {
    let root = URL(fileURLWithPath: "/tmp/kns-\(UUID().uuidString.prefix(8).lowercased())")
    let allowed = root.appendingPathComponent("allowed"), outside = root.appendingPathComponent("outside")
    for url in [root, allowed, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    defer { try? FileManager.default.removeItem(at: root) }
    let inside = try listener(allowed.appendingPathComponent("s").path), elsewhere = try listener(outside.appendingPathComponent("s").path)
    defer { close(inside); close(elsewhere) }
    let profile = try workerLikeProfile(allowed: allowed, outside: outside)

    // The program's /proc lists itself and its supervisor, PID 1, inside the same namespaces
    // and Landlock domain (Landlock lets a confined process read only the
    // memory of processes in its own domain or one nested in it).
    // (Its PID is not fixed: the supervisor's check for an ancestor's listener
    // briefly takes one.)
    let state = try confine(profile, ["namespace-state", deny], in: root)
    let fields = state.out.split(separator: " ")
    #expect(state.status == 0 && fields.count == 5 && fields[0] != "pid=1"
            && fields.dropFirst().joined(separator: " ") == "processes=2 uid=\(getuid()) netdevs=lo confined=yes\n",
            "\(state)")
    // The supervisor, outside the user namespace, still decides each connect.
    #expect(try confine(profile, ["connect-unix", allowed.appendingPathComponent("s").path], in: root).out == "connected\n")
    #expect(try confine(profile, ["connect-unix", outside.appendingPathComponent("s").path], in: root).out
        == "errno \(EACCES)\n")
    #expect(try confine(profile, ["exit", "7"], in: root).status == 7)
    // L10B: without unix-connect, the program is the namespaces' PID 1, unsupervised
    // (the manager's helpers through the package's koala-confine).
    #expect(try confine(profile.filter { !$0.hasPrefix("unix-connect") }, ["exit", "3"], in: root).status == 3)
}

/// A process's children, from /proc (empty once it is gone).
private func children(_ pid: pid_t) -> [pid_t] {
    let text = (try? String(contentsOfFile: "/proc/\(pid)/task/\(pid)/children", encoding: .utf8)) ?? ""
    return text.split(separator: " ").compactMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

/// Ended: gone, or a zombie not yet reaped.
private func ended(_ pid: pid_t) -> Bool {
    guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
          let close = stat.lastIndex(of: ")") else { return true }
    return stat[stat.index(close, offsetBy: 2)] == "Z"
}

/// koala-confine with `profile`, running the probe's `wait-term`, once it is
/// ready: the outer koala-confine, the inner supervisor and the program.
private func startWaitTerm(_ file: URL) throws -> (process: Process, inner: [pid_t], program: [pid_t]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try products("koala-confine"))
    process.arguments = ["--profile", file.path, "--", try products("KoalaConfinementProbe"), "wait-term"]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let ready = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    let inner = children(process.processIdentifier)
    let program = inner.flatMap(children)
    #expect(ready == "ready\n" && inner.count == 1 && program.count == 1, "\(ready) \(inner) \(program)")
    return (process, inner, program)
}

/// Waits up to 5 s for every one of `pids` to end.
private func allEnd(_ pids: [pid_t]) -> Bool {
    for _ in 0..<50 where !pids.allSatisfy(ended) { usleep(100_000) }
    return pids.allSatisfy(ended)
}

// The manager's recovery (and S04A2A's idle-kill) SIGKILLs the run's owner,
// the outer koala-confine. The inner supervisor, PID 1 of the namespaces, and
// the program under it must end with it, as the worker ends with its
// koala-confine without namespaces. And a SIGTERM to the outer one reaches the
// program, which ends as it chose. (Both failed while the outer one's Landlock
// domain scoped signals: the inner one's domain is not nested in it.)
@Test(.enabled(if: landlockABI() >= 6 && pidfdGetfdAvailable() && Namespaces.available,
               "needs Landlock ABI 6, pidfd_getfd and user namespaces"))
func theProgramEndsWithItsOuterKoalaConfineAndGetsItsSignals() throws {
    let root = URL(fileURLWithPath: "/tmp/kns-\(UUID().uuidString.prefix(8).lowercased())")
    let allowed = root.appendingPathComponent("allowed"), outside = root.appendingPathComponent("outside")
    for url in [root, allowed, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("probe.profile")
    try (try workerLikeProfile(allowed: allowed, outside: outside).joined(separator: "\n") + "\n")
        .write(to: file, atomically: true, encoding: .utf8)

    let killed = try startWaitTerm(file)
    kill(killed.process.processIdentifier, SIGKILL)
    let survivors = killed.inner + killed.program
    #expect(allEnd([killed.process.processIdentifier] + survivors),
            "still running after the outer one was killed: \(survivors.filter { !ended($0) })")
    for pid in survivors where !ended(pid) { kill(pid, SIGKILL) }
    killed.process.waitUntilExit()

    let termed = try startWaitTerm(file)
    kill(termed.process.processIdentifier, SIGTERM)
    let ends = allEnd([termed.process.processIdentifier] + termed.inner + termed.program)
    for pid in termed.inner + termed.program where !ended(pid) { kill(pid, SIGKILL) }
    termed.process.waitUntilExit()
    #expect(ends && termed.process.terminationStatus == 9, "\(ends) \(termed.process.terminationStatus)")
}

@Test(.enabled(if: landlockABI() >= 6 && !Namespaces.available, "runs where the host refuses user namespaces"))
func koalaConfineRefusesNamespacesTheHostRefuses() throws {
    let root = URL(fileURLWithPath: "/tmp/kns-\(UUID().uuidString.prefix(8).lowercased())")
    let allowed = root.appendingPathComponent("allowed"), outside = root.appendingPathComponent("outside")
    for url in [root, allowed, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    defer { try? FileManager.default.removeItem(at: root) }
    let ran = try confine(try workerLikeProfile(allowed: allowed, outside: outside), ["exit", "0"], in: root)
    #expect(ran.status == 70 && ran.out.isEmpty, "\(ran)")
}
#endif
