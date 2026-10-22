// L04B1: a test fixture for KoalaSystemTests. Runs verifyConfined(probe:)
// on its first argument and exits 0 if this process is confined, or prints the
// reason and exits 70. Not installed.
// L07E2: `connect-unix PATH` (`@NAME` for an abstract address) connects to a
// Unix socket and prints `connected` or `errno N`; `exit N` exits with N;
// `child-connect-unix PATH` does the connect in a child process (L07E3).
// `wait-term` waits for SIGTERM and exits 9 (L07E3).
import KoalaSystem
#if os(Linux)
import Glibc
#endif

#if os(Linux)
let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "connect-unix" {
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    var bytes = Array(arguments[2].utf8)
    if bytes.first == UInt8(ascii: "@") { bytes[0] = 0 }  // abstract
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in bytes.prefix(buffer.count - 1).enumerated() { buffer[index] = byte }
    }
    let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + (bytes.first == 0 ? 0 : 1))
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
    }
    print(result == 0 ? "connected" : "errno \(errno)")
    exit(0)
}
if arguments.count == 3, arguments[1] == "exit", let code = Int32(arguments[2]) { exit(code) }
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
