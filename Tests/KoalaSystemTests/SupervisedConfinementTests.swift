// L07E2: koala-confine and its connect supervision (koala_exec_supervised),
// with the confinement probe as the program: Unix connects only inside the
// profile's directories, through the supervising parent; abstract addresses,
// `..` forms and paths outside refused with EACCES; the program's exit status
// passed through; a bad profile refused with exit 70 and the program never run;
// SIGTERM to the launcher forwarded even when it started with SIGTERM blocked.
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

private func confine(_ profile: [String], _ arguments: [String], in directory: URL, program: String? = nil) throws -> Run {
    let file = directory.appendingPathComponent("probe.profile")
    try (profile.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try products("koala-confine"))
    process.arguments = ["--profile", file.path, "--", try program ?? products("KoalaConfinementProbe")] + arguments
    let output = Pipe(), error = Pipe()
    process.standardOutput = output; process.standardError = error
    try process.run(); process.waitUntilExit()
    return Run(status: process.terminationStatus,
               output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
               error: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

@Test(.enabled(if: landlockABI() >= 6 && pidfdGetfdAvailable(),
               "needs Landlock ABI 6 and pidfd_getfd (a container's default seccomp profile refuses it)"))
func unixConnectsAreSupervisedToTheProfilesDirectories() throws {
    let root = URL(fileURLWithPath: "/tmp/kcs-\(UUID().uuidString.prefix(8).lowercased())")
    let allowed = root.appendingPathComponent("allowed"), outside = root.appendingPathComponent("outside")
    for url in [root, allowed, outside] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    defer { try? FileManager.default.removeItem(at: root) }
    let inside = try listener(allowed.appendingPathComponent("s").path), elsewhere = try listener(outside.appendingPathComponent("s").path)
    defer { close(inside); close(elsewhere) }
    let probe = try products("KoalaConfinementProbe")
    let profile = programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
        + ["rx \(probe)", "ro /proc", "rw \(allowed.path)", "rw \(outside.path)", "unix-connect \(allowed.path)"]
        + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }

    let connected = try confine(profile, ["connect-unix", allowed.appendingPathComponent("s").path], in: root)
    #expect(connected.output == "connected\n", "\(connected)")
    // Landlock allows the outside directory (rw), so only the supervisor refuses it.
    let refused = try confine(profile, ["connect-unix", outside.appendingPathComponent("s").path], in: root)
    #expect(refused.output == "errno \(EACCES)\n" && refused.error.contains("refused connect to \(outside.path)/s"), "\(refused)")
    #expect(try confine(profile, ["connect-unix", "\(allowed.path)/../outside/s"], in: root).output == "errno \(EACCES)\n")
    #expect(try confine(profile, ["connect-unix", "@koala-abstract-\(UUID().uuidString)"], in: root).output == "errno \(EACCES)\n")
    // L07E3: a descendant's connect is decided and made on its own socket.
    #expect(try confine(profile, ["child-connect-unix", allowed.appendingPathComponent("s").path], in: root).output
        == "connected\n")
    #expect(try confine(profile, ["child-connect-unix", outside.appendingPathComponent("s").path], in: root).output
        == "errno \(EACCES)\n")
    // L08C4: one process's connects are each decided. A refusal must not
    // turn the next connects into EFAULT (the supervisor's memory read once
    // passed process_vm_readv's flags as an int, so its upper half was
    // whatever the register held).
    let sequence = try confine(profile, ["connect-unix-each", outside.appendingPathComponent("s").path,
                                         allowed.appendingPathComponent("s").path, outside.appendingPathComponent("s").path,
                                         allowed.appendingPathComponent("s").path, allowed.appendingPathComponent("missing").path],
                               in: root)
    #expect(sequence.output == "errno \(EACCES)\nconnected\nerrno \(EACCES)\nconnected\nerrno \(ENOENT)\n", "\(sequence)")
    // The program's exit status is the launcher's.
    #expect(try confine(profile, ["exit", "7"], in: root).status == 7)
    // Without unix-connect lines, connect is not supervised at all, but a
    // TCP connect is still refused by Landlock (the self-check).
    let plain = try confine(profile.filter { !$0.hasPrefix("unix-connect") }, ["exit", "3"], in: root)
    #expect(plain.status == 3)
}

// L07E3: the worker runtime starts koala-confine from a Swift thread whose
// mask blocks SIGTERM, which the fork inherits; the supervisor must still
// forward SIGTERM to the program.
@Test(.enabled(if: landlockABI() >= 6 && pidfdGetfdAvailable(),
               "needs Landlock ABI 6 and pidfd_getfd (a container's default seccomp profile refuses it)"))
func sigtermToTheSupervisorReachesTheProgramWhenTheLauncherBlockedIt() throws {
    let root = URL(fileURLWithPath: "/tmp/kcs-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let probe = try products("KoalaConfinementProbe")
    let profile = programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
        + ["rx \(probe)", "ro /proc", "unix-connect \(root.path)"]
        + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }
    let file = root.appendingPathComponent("probe.profile")
    try (profile.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

    var output: [Int32] = [0, 0]
    #expect(pipe(&output) == 0)
    defer { close(output[0]) }
    let values = [try products("koala-confine"), "--profile", file.path, "--", probe, "wait-term"]
    var argv = values.map { strdup($0) }; argv.append(nil)
    defer { argv.forEach { free($0) } }
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    var term = sigset_t(), previous = sigset_t()
    sigemptyset(&term); sigaddset(&term, SIGTERM)
    pthread_sigmask(SIG_BLOCK, &term, &previous)
    var pid: pid_t = 0
    let spawned = spawnMapped(values[0], argv, envp, map: [(source: output[1], target: 1), (source: 2, target: 2)], pid: &pid)
    pthread_sigmask(SIG_SETMASK, &previous, nil)
    close(output[1])
    try #require(spawned == 0)
    var ready = [UInt8](repeating: 0, count: 6)
    #expect(read(output[0], &ready, 6) == 6 && String(decoding: ready, as: UTF8.self) == "ready\n")

    kill(pid, SIGTERM)
    var status: Int32 = 0, waited: pid_t = 0
    for _ in 0..<100 where waited == 0 {
        waited = waitpid(pid, &status, WNOHANG)
        if waited == 0 { usleep(50_000) }
    }
    if waited == 0 { kill(pid, SIGKILL); waitpid(pid, &status, 0) }
    // The program's exit status (9, from its SIGTERM handler) is the launcher's.
    #expect(waited == pid && (status & 0x7f) == 0 && (status >> 8) & 0xff == 9, "status \(status)")
}

@Test(.enabled(if: landlockABI() >= 6, "needs Landlock ABI 6"))
func aBadProfileIsRefusedAndTheProgramNeverRuns() throws {
    let root = URL(fileURLWithPath: "/tmp/kcs-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let marker = root.appendingPathComponent("ran")
    for profile in [["syscall not_a_syscall"], ["teleport /tmp"], ["rw relative/path"], ["deny-probe /proc/self/status", "ro /proc"]] {
        let run = try confine(profile + ["rx /usr/bin/touch"], [marker.path], in: root, program: "/usr/bin/touch")
        #expect(run.status == 70 && run.error.hasPrefix("koala-confine: refused"), "\(profile): \(run)")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
#endif
