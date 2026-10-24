// L04B1: a test fixture for KoalaSystemTests. Runs verifyConfined(probe:)
// on its first argument and exits 0 if this process is confined, or prints the
// reason and exits 70. Not installed.
// L07E2: `connect-unix PATH` (`@NAME` for an abstract address) connects to a
// Unix socket and prints `connected` or `errno N`; `exit N` exits with N;
// `child-connect-unix PATH` does the connect in a child process (L07E3).
// `connect-unix-each PATH...` connects to each in turn, one process (L08C4).
// `wait-term` waits for SIGTERM and exits 9 (L07E3).
// `signal-source` handles SIGINT through installSignalSource and exits 130 (L08A).
// `core-state`, `core-dumps-off none|registers` (L09D); `signal-mask` (L09G);
// `namespace-state DENY` (L09F2).
// L10A: `socketpair stream|dgram` prints `ok` or `errno N`; `nested-namespaces`
// tries each way to make a namespace, then a thread and a child process;
// `foreign-listener PROGRAM ARGS...` installs a seccomp filter with a
// listener that is not Koala's (it allows everything) and runs PROGRAM.
import KoalaSystem
#if os(Linux)
import CKoalaSystem
import Dispatch
import Glibc
#endif

#if os(Linux)
let arguments = CommandLine.arguments
/// `connected` or `errno N`, for one connect on a new socket.
func connectUnix(_ path: String, fullLength: Bool = false) -> String {
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    if fd < 0 { return "errno \(errno)" }  // L10A: no Unix socket at all
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    var bytes = Array(path.utf8)
    if bytes.first == UInt8(ascii: "@") { bytes[0] = 0 }  // abstract
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in bytes.prefix(buffer.count - 1).enumerated() { buffer[index] = byte }
    }
    // C programs often pass the whole structure (the escape probe does).
    let length = fullLength ? socklen_t(MemoryLayout<sockaddr_un>.size)
        : socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + (bytes.first == 0 ? 0 : 1))
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
    }
    return result == 0 ? "connected" : "errno \(errno)"
}
if arguments.count == 3, arguments[1] == "connect-unix" {
    print(connectUnix(arguments[2]))
    exit(0)
}
// L08C4: several connects from one process, one line each (the supervisor
// must decide every one, not only the first).
if arguments.count >= 3, arguments[1] == "connect-unix-each" {
    for path in arguments.dropFirst(2) { print(connectUnix(path, fullLength: true)) }
    exit(0)
}
if arguments.count == 3, arguments[1] == "exit", let code = Int32(arguments[2]) { exit(code) }
if arguments.count == 3, arguments[1] == "socketpair", ["stream", "dgram"].contains(arguments[2]) {
    var pair: [Int32] = [-1, -1]
    let type = arguments[2] == "stream" ? SOCK_STREAM : SOCK_DGRAM
    let made = socketpair(AF_UNIX, Int32(type.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &pair)
    print(made == 0 ? "ok" : "errno \(errno)")
    exit(0)
}
// L10A: `unshare=E clone=E setns=E clone3=E thread=T child=C`, each the
// call's errno (0: it succeeded) and whether a thread and a child process
// still start.
if arguments.count == 2, arguments[1] == "nested-namespaces" {
    var unshared: Int32 = 0, cloned: Int32 = 0, joined: Int32 = 0, cloned3: Int32 = 0
    koala_test_nested_namespaces(&unshared, &cloned, &joined, &cloned3)
    var thread = pthread_t()
    let threaded = pthread_create(&thread, nil, { _ in nil }, nil) == 0 && pthread_join(thread, nil) == 0
    var pid: pid_t = 0
    let values: [String] = [arguments[0], "exit", "0"]
    var argv = values.map { strdup($0) }; argv.append(nil)
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    var status: Int32 = -1
    if spawnMapped(arguments[0], argv, envp, map: [(source: 2, target: 2)], pid: &pid) == 0 { waitpid(pid, &status, 0) }
    print("unshare=\(unshared) clone=\(cloned) setns=\(joined) clone3=\(cloned3) thread=\(threaded ? "ok" : "failed") child=\(status == 0 ? "ok" : "failed")")
    exit(0)
}
// L10B: `pid1-caps` prints PID 1's effective capabilities (/proc/1/status
// CapEff): in a supervised program's namespaces, the inner koala-confine.
if arguments.count == 2, arguments[1] == "pid1-caps" {
    let status = (try? String(contentsOfFile: "/proc/1/status", encoding: .utf8)) ?? ""
    let line = status.split(separator: "\n").first { $0.hasPrefix("CapEff:") }
    print(line.map { $0.dropFirst(7).trimmingCharacters(in: .whitespaces) } ?? "unreadable")
    exit(0)
}
if arguments.count >= 3, arguments[1] == "foreign-listener" {
    let installed = koala_test_install_foreign_listener()
    guard installed == 0 else { print("foreign listener: errno \(installed)"); exit(1) }
    var argv = arguments.dropFirst(2).map { strdup($0) }; argv.append(nil)
    execv(arguments[2], argv)
    print("exec: errno \(errno)"); exit(1)
}
// L09D: `core-state` prints `dumpable=D filter=F core=C` (PR_GET_DUMPABLE,
// /proc/self/coredump_filter, RLIMIT_CORE's soft limit); `core-dumps-off
// none|registers` applies CoreDumps.off, prints its own state, then runs
// `core-state` as a child (what a program it starts inherits).
func coreState() -> String {
    let filter = (try? String(contentsOfFile: "/proc/self/coredump_filter", encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
    var limit = rlimit()
    getrlimit(__rlimit_resource_t(RLIMIT_CORE.rawValue), &limit)
    return "dumpable=\(CoreDumps.dumpable ? 1 : 0) filter=\(filter) core=\(limit.rlim_cur)"
}
if arguments.count == 2, arguments[1] == "core-state" { print(coreState()); exit(0) }
// L09F2/L09F3: `namespace-state DENY` prints `pid=P processes=N uid=U
// netdevs=A,B confined=yes|REASON`: this process's PID, how many processes
// its /proc lists, its uid, its network devices (/proc/net/dev) and
// verifyConfined(probe: DENY).
if arguments.count == 3, arguments[1] == "namespace-state" {
    var processes = 0
    if let directory = opendir("/proc") {
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if !name.isEmpty && name.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { processes += 1 }
        }
        closedir(directory)
    }
    var devices: [String] = []
    if let file = fopen("/proc/net/dev", "r") {
        var line = [CChar](repeating: 0, count: 512), number = 0
        while fgets(&line, Int32(line.count), file) != nil {
            number += 1
            let text = String(cString: line)
            if number > 2, let colon = text.firstIndex(of: ":") {
                devices.append(String(text[..<colon]).filter { $0 != " " })
            }
        }
        fclose(file)
    }
    var confined = "yes"
    do { try verifyConfined(probe: arguments[2]) } catch { confined = "\(error)" }
    print("pid=\(getpid()) processes=\(processes) uid=\(getuid()) netdevs=\(devices.sorted().joined(separator: ",")) confined=\(confined)")
    exit(0)
}
// L09G: `signal-mask` prints this process's blocked and ignored signals
// (/proc/self/status SigBlk and SigIgn, hexadecimal).
if arguments.count == 2, arguments[1] == "signal-mask" {
    let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    for line in status.split(separator: "\n") where line.hasPrefix("SigBlk:") || line.hasPrefix("SigIgn:") {
        print(line.replacingOccurrences(of: "\t", with: " "))
    }
    exit(0)
}
if arguments.count == 3, arguments[1] == "core-dumps-off", ["none", "registers"].contains(arguments[2]) {
    do { try CoreDumps.off(arguments[2] == "none" ? .none : .registersOnly) } catch { print("\(error)"); exit(70) }
    print(coreState())
    fflush(nil)  // before the child's line
    var pid: pid_t = 0
    let values: [String] = [arguments[0], "core-state"]
    var argv = values.map { strdup($0) }; argv.append(nil)
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    guard spawnMapped(arguments[0], argv, envp, map: [(source: 1, target: 1), (source: 2, target: 2)], pid: &pid) == 0 else {
        print("spawn failed"); exit(1)
    }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    exit(0)
}
// L07E3: the same connect from a child process (a supervised program's
// descendants connect too).
if arguments.count == 3, arguments[1] == "child-connect-unix" {
    var pid: pid_t = 0
    let values: [String] = [arguments[0], "connect-unix", arguments[2]]
    var argv = values.map { strdup($0) }; argv.append(nil)
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    guard spawnMapped(arguments[0], argv, envp, map: [(source: 1, target: 1), (source: 2, target: 2)], pid: &pid) == 0 else {
        print("spawn failed"); exit(1)
    }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    exit(0)
}
// L07E3: `wait-term` unblocks SIGTERM, prints `ready` and waits; on SIGTERM
// it exits 9 (the launcher forwards the signal).
if arguments.count == 2, arguments[1] == "wait-term" {
    signal(SIGTERM) { _ in _exit(9) }
    var term = sigset_t()
    sigemptyset(&term)
    sigaddset(&term, SIGTERM)
    sigprocmask(SIG_UNBLOCK, &term, nil)
    _ = "ready\n".withCString { write(1, $0, 6) }
    while true { pause() }
}
// L08A: `signal-source` is a program as a shell starts it (nothing blocked
// on its main thread) that handles SIGINT with installSignalSource from a
// background task, then idles in dispatchMain; on SIGINT it exits 130.
// `signal-source-blocked` starts with every signal blocked on the main
// thread; observed (/proc), Swift's pool threads then block SIGINT and the
// main thread does not: the state `koala exec` runs in (L08A's W09A1 run).
if arguments.count == 2, arguments[1] == "signal-source" || arguments[1] == "signal-source-blocked" {
    var mask = sigset_t()
    if arguments[1] == "signal-source" { sigemptyset(&mask) } else { sigfillset(&mask) }
    pthread_sigmask(SIG_SETMASK, &mask, nil)
    Task.detached {
        // Kept for the process's life, as every caller keeps its source.
        let source = installSignalSource(SIGINT) { _exit(130) }
        _ = "ready\n".withCString { write(1, $0, 6) }
        while true { try? await Task.sleep(for: .seconds(3600)); _ = source }
    }
    dispatchMain()
}
guard arguments.count == 2 else {
    print("usage: KoalaConfinementProbe PROBE_PATH | connect-unix PATH | exit N")
    exit(2)
}
do {
    try verifyConfined(probe: arguments[1])
    print("confined")
    exit(0)
} catch {
    print("refused: \(error)")
    exit(70)
}
#else
print("KoalaConfinementProbe is Linux only")
exit(2)
#endif
