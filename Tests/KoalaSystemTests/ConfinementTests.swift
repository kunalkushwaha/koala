// L04B1: spawnConfined, verifyConfined and confinementStatus, against real
// programs. The syscall lists were learned with `strace -f` in the pinned
// Swift image (docs/tasks/L04B1.md); a program that needs more fails closed
// (EPERM), which these tests would show.
#if os(Linux)
import Foundation
import KoalaSecretFiles
import KoalaSystem
import Testing

private let libraries: [(String, Confinement.Access)] = [
    ("/lib/x86_64-linux-gnu", .readExecute), ("/usr/lib/x86_64-linux-gnu", .readExecute),
    ("/lib64", .readExecute), ("/etc/ld.so.cache", .read),
]
private let catSyscalls = ["access", "arch_prctl", "brk", "close", "execve", "exit_group", "fadvise64", "fstat",
                           "getrandom", "mmap", "mprotect", "munmap", "openat", "pread64", "prlimit64", "read",
                           "rseq", "set_robust_list", "set_tid_address", "write"]
private let bashSyscalls = ["access", "arch_prctl", "brk", "close", "connect", "execve", "exit_group", "fstat",
                            "getegid", "geteuid", "getgid", "getpeername", "getpgrp", "getpid", "getppid",
                            "getrandom", "getuid", "ioctl", "lseek", "mmap", "mprotect", "munmap", "newfstatat",
                            "openat", "pread64", "prlimit64", "read", "rseq", "rt_sigaction", "rt_sigprocmask",
                            "set_robust_list", "set_tid_address", "socket", "uname", "write", "fcntl", "dup2"]
private let probeSyscalls = ["access", "arch_prctl", "brk", "close", "execve", "exit_group", "fstat", "futex",
                             "getrandom", "gettid", "ioctl", "mmap", "mprotect", "munmap", "newfstatat", "openat",
                             "prctl", "pread64", "prlimit64", "read", "readlink", "readlinkat", "rseq",
                             "rt_sigaction", "sched_getaffinity", "set_robust_list", "set_tid_address",
                             "sigaltstack", "write"]

private struct Ran { let started: Int32; let status: Int32; let out: String; let err: String }

/// Starts `program` (confined, or unconfined with `confinement: nil`) with
/// stdout and stderr captured and stdin from /dev/null, and waits for it.
private func run(_ program: String, _ arguments: [String], _ confinement: Confinement?) -> Ran {
    var out: [Int32] = [0, 0], err: [Int32] = [0, 0]
    _ = pipe(&out); _ = pipe(&err)
    let null = open("/dev/null", O_RDONLY)
    defer { close(null) }
    let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
    var pid: pid_t = 0
    let map: [(source: Int32, target: Int32)] = [(null, 0), (out[1], 1), (err[1], 2)]
    let started = confinement.map { spawnConfined(program, argv, envp, map: map, confinement: $0, pid: &pid) }
        ?? spawnMapped(program, argv, envp, map: map, pid: &pid)
    close(out[1]); close(err[1])
    func drain(_ fd: Int32) -> String {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true { let n = read(fd, &buffer, buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
        close(fd)
        return String(decoding: data, as: UTF8.self)
    }
    let stdout = drain(out[0]), stderr = drain(err[0])
    var status: Int32 = 0
    if started == 0 { waitpid(pid, &status, 0) }
    let exit = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    return Ran(started: started, status: exit, out: stdout, err: stderr)
}

private func scratch() throws -> String {
    var template = Array("/tmp/koala-confine-XXXXXX".utf8CString)
    guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
    return String(cString: made)
}

private func catConfinement(_ allowed: String, syscalls: [String] = catSyscalls) -> Confinement {
    Confinement(paths: [("/usr/bin/cat", .readExecute), (allowed, .read)] + libraries,
                tcpConnectPorts: [], syscalls: syscalls)
}

/// The fixture executable, built next to the test bundle.
private func probeExecutable() throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent("KoalaConfinementProbe").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

@Suite(.serialized)
struct ConfinementTests {
    @Test func landlockAllowsTheGrantedFileAndRefusesTheRest() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try "granted\n".write(toFile: "\(directory)/file", atomically: true, encoding: .utf8)
        let granted = run("/usr/bin/cat", ["\(directory)/file"], catConfinement(directory))
        #expect(granted.started == 0 && granted.status == 0 && granted.out == "granted\n", "\(granted)")
        let refused = run("/usr/bin/cat", ["/etc/hostname"], catConfinement(directory))
        #expect(refused.started == 0 && refused.status == 1 && refused.err.contains("Permission denied"), "\(refused)")
    }

    @Test func seccompRefusesASyscallNotOnTheList() throws {
        // Landlock grants the port; only seccomp (no "socket") refuses.
        let listener = try loopbackListener()
        defer { close(listener.fd) }
        let ran = run("/usr/bin/bash", ["-c", "exec 3<>/dev/tcp/127.0.0.1/\(listener.port) && echo connected"],
                      Confinement(paths: [("/usr/bin/bash", .readExecute)] + libraries, tcpConnectPorts: [listener.port],
                                  syscalls: bashSyscalls.filter { $0 != "socket" }))
        #expect(ran.started == 0 && ran.status != 0 && ran.out.isEmpty, "\(ran)")
        #expect(ran.err.contains("Operation not permitted"), "\(ran)")
    }

    @Test func nothingStartsWhenConfinementCannotBeApplied() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let marker = "\(directory)/started"
        let touch = catSyscalls + ["utimensat", "dup2"]
        func attempt(_ c: Confinement) -> Ran { run("/usr/bin/touch", [marker], c) }
        let base = Confinement(paths: [("/usr/bin/touch", .readExecute), (directory, .readWrite)] + libraries,
                               tcpConnectPorts: [], syscalls: touch)
        // The positive control: with a usable confinement, touch runs.
        let control = attempt(base)
        #expect(control.started == 0 && control.status == 0 && FileManager.default.fileExists(atPath: marker), "\(control)")
        try FileManager.default.removeItem(atPath: marker)

        var tooNew = base
        tooNew.minimumLandlockABI = 99
        #expect(attempt(tooNew).started == ENOSYS)
        var unknown = base
        unknown.syscalls.append("no_such_syscall")
        #expect(attempt(unknown).started == EINVAL)
        var missing = base
        missing.paths.append(("\(directory)/does-not-exist", .read))
        #expect(attempt(missing).started == ENOENT)
        var notExecutable = base
        notExecutable.paths.removeAll { $0.path == "/usr/bin/touch" }
        #expect(attempt(notExecutable).started == EACCES)
        #expect(!FileManager.default.fileExists(atPath: marker), "a refused spawn ran the program")
    }

    @Test func verifyConfinedPassesOnlyInAConfinedProcess() throws {
        let probe = try probeExecutable()
        let home = NSHomeDirectory()
        let confinement = Confinement(
            paths: [(probe, .readExecute), ("/usr/lib/swift/linux", .readExecute)] + libraries,
            tcpConnectPorts: [], syscalls: probeSyscalls, procfsRead: true)
        let confined = run(probe, [home], confinement)
        #expect(confined.started == 0 && confined.status == 0 && confined.out == "confined\n", "\(confined)")

        let unconfined = run(probe, [home], nil)
        #expect(unconfined.status == 70 && unconfined.out.contains("no_new_privs is not set"), "\(unconfined)")

        // no_new_privs set and (in a container) an outer seccomp filter, but no
        // Koala filter: the canary refuses it. On a bare host, seccomp mode 0.
        let outerOnly = run("/usr/bin/setpriv", ["--no-new-privs", probe, home], nil)
        #expect(outerOnly.status == 70 && (outerOnly.out.contains("Koala's seccomp filter is not installed")
                                           || outerOnly.out.contains("no seccomp filter is installed (mode 0)")), "\(outerOnly)")

        // Confined, but the probe path is granted: Landlock does not refuse it.
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var granted = confinement
        granted.paths.append((directory, .read))
        let notRefused = run(probe, [directory], granted)
        #expect(notRefused.status == 70 && notRefused.out.contains("Landlock does not refuse"), "\(notRefused)")
    }

    @Test func theParentTellsAConfinedChildFromAnUnconfinedOne() throws {
        // The test may itself run under an outer filter (Docker's); the check
        // must not count that one.
        func running(_ confinement: Confinement?) throws -> (confined: Bool, status: (noNewPrivs: Bool, seccompFilters: Int)?) {
            var input: [Int32] = [0, 0]
            _ = pipe(&input)
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/cat"), nil]
            let envp: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { argv.forEach { free($0) } }
            var pid: pid_t = 0
            let map: [(source: Int32, target: Int32)] = [(input[0], 0)]
            let started = confinement.map { spawnConfined("/usr/bin/cat", argv, envp, map: map, confinement: $0, pid: &pid) }
                ?? spawnMapped("/usr/bin/cat", argv, envp, map: map, pid: &pid)
            close(input[0])
            guard started == 0 else { close(input[1]); return (false, nil) }
            usleep(200_000)  // cat is now blocked reading its stdin
            let result = (isConfinedChild(pid: pid), KoalaSystem.confinementStatus(pid: pid))
            close(input[1])
            var code: Int32 = 0
            waitpid(pid, &code, 0)
            return result
        }
        let ownStatus = KoalaSystem.confinementStatus(pid: 0)
        let own = try #require(ownStatus)
        let confined = try running(Confinement(paths: [("/usr/bin/cat", .readExecute)] + libraries,
                                               tcpConnectPorts: [], syscalls: catSyscalls))
        #expect(confined.confined && confined.status?.noNewPrivs == true
                && confined.status?.seccompFilters == own.seccompFilters + 1, "\(confined) own \(own)")
        let unconfined = try running(nil)
        #expect(!unconfined.confined && unconfined.status?.seccompFilters == own.seccompFilters, "\(unconfined) own \(own)")
    }

    @Test func tcpConnectsOnlyToGrantedPorts() throws {
        let listener = try loopbackListener()
        defer { close(listener.fd) }
        let script = "exec 3<>/dev/tcp/127.0.0.1/\(listener.port) && echo connected"
        func bash(_ ports: [UInt16]) -> Ran {
            run("/usr/bin/bash", ["-c", script],
                Confinement(paths: [("/usr/bin/bash", .readExecute)] + libraries, tcpConnectPorts: ports,
                            syscalls: bashSyscalls))
        }
        let refused = bash([])
        #expect(refused.started == 0 && refused.status != 0 && refused.err.contains("Permission denied"), "\(refused)")
        let granted = bash([listener.port])
        #expect(granted.started == 0 && granted.status == 0 && granted.out == "connected\n", "\(granted)")
    }
}

/// A listening socket on a free loopback port.
private func loopbackListener() throws -> (fd: Int32, port: UInt16) {
    let listener = socket(AF_INET, LibC.streamSocket, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard listen(listener, 8) == 0 else { close(listener); throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(listener, $0, &length) } }
    return (listener, UInt16(bigEndian: address.sin_port))
}
/// L06D1: a confined helper cannot read the secret store. The sandbox grants
/// a sibling of the secret root (as a helper is granted its own paths) and
/// not the root; the same item is readable when granted, so the refusal is
/// the sandbox's.
@Test func aConfinedProcessCannotReadTheSecretStore() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let storage = directory + "/storage", root = directory + "/secrets"
    #expect(mkdir(storage, 0o700) == 0)
    #expect(mkdir(directory + "/config", 0o700) == 0)
    let files = OwnerOnlySecretFiles(root: root, namespace: "guest-secret.v1", keyPath: directory + "/config/secret.key")
    try files.replace(name: "token", .init(metadata: Data("{}".utf8), secret: Data("l06d1-canary".utf8)))
    let item = root + "/guest-secret.v1/token"
    let refused = run("/usr/bin/cat", [item], catConfinement(storage))
    #expect(refused.started == 0 && refused.status != 0)
    #expect(refused.out.isEmpty && refused.err.contains("Permission denied"), "\(refused.err)")
    // Granted, the file reads, and is sealed: its record, never the secret.
    let granted = run("/usr/bin/cat", [item], catConfinement(root))
    #expect(granted.status == 0 && granted.out.contains("\"sealed\""), "\(granted.err)")
    #expect(!granted.out.contains("l06d1-canary"))
}
#endif
