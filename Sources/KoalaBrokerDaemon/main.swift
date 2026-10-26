// koala-broker (B01A1): the policy-driven credential broker. The manager starts
// it with its control socket on FD 3; it exits when that socket closes.
//
//   koala-broker [--policies DIR] (--audit FILE | --audit-fd N) [--keychain PATH]
//                [--credentials DIR --credential-key FILE]   (Linux, L06D3a)

import KoalaSystem
import Foundation
import KoalaBroker

var arguments = Array(CommandLine.arguments.dropFirst())
var options: [String: String] = [:]
while arguments.count >= 2,
      ["--policies", "--audit", "--audit-fd", "--keychain", "--credentials", "--credential-key"].contains(arguments[0]) {
    options[arguments[0]] = arguments[1]
    arguments.removeFirst(2)
}
// Host tests: --policies DIR --audit FILE. The App-Sandboxed production broker
// (B01A2b) reads no files outside its container: policies arrive over FD 3 and
// the audit log is an inherited descriptor (--audit-fd 4).
let auditFD = options["--audit-fd"].flatMap { Int32($0) }
guard arguments.isEmpty, options["--policies"].map({ $0.hasPrefix("/") }) ?? true,
      (options["--audit"] != nil) != (auditFD != nil), options["--audit"].map({ $0.hasPrefix("/") }) ?? true,
      auditFD.map({ $0 > 3 }) ?? true,
      (options["--credentials"] != nil) == (options["--credential-key"] != nil),
      [options["--credentials"], options["--credential-key"]].allSatisfy({ $0.map { $0.hasPrefix("/") } ?? true }) else {
    brokerLog("usage: koala-broker [--policies /DIR] (--audit /FILE | --audit-fd N) [--keychain /PATH]"
              + " [--credentials /DIR --credential-key /FILE]")
    exit(2)
}
var control = stat()
guard fstat(3, &control) == 0, control.st_mode & S_IFMT == S_IFSOCK else {
    brokerLog("refused: FD 3 must be the manager control socket")
    exit(2)
}
_ = fcntl(3, F_SETFD, FD_CLOEXEC)
#if os(Linux)
// L04B4: confined, or nothing is read: the control socket carries the
// guest-facing requests. "/" is never in the broker's profile.
do { try verifyConfined(probe: "/") } catch {
    brokerLog("refused: koala-broker is not confined: \(error)")
    exit(1)
}
// L09D: no core of the credentials it holds.
do { try CoreDumps.off(.none, inherited: true) } catch {
    brokerLog("refused: \(error)")
    exit(1)
}
#endif
signal(SIGPIPE, SIG_IGN)
var files = rlimit()
#if canImport(Darwin)
let openFiles = RLIMIT_NOFILE
#else
let openFiles = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)  // L01C4: an enum in Glibc
#endif
if getrlimit(openFiles, &files) == 0 && files.rlim_cur < 4096 {
    files.rlim_cur = min(4096, files.rlim_max)
    setrlimit(openFiles, &files)
}
#if os(Linux)
// L06D3a: the broker's own credential store (absent: credential calls refuse).
if let root = options["--credentials"], let key = options["--credential-key"] {
    BrokerCredential.configure(root: root, key: key)
}
#else
if options["--credentials"] != nil {
    brokerLog("refused: --credentials is for Linux; macOS uses the Keychain")
    exit(2)
}
#endif
do {
    let audit = try auditFD.map { try BrokerAudit(descriptor: $0) } ?? BrokerAudit(path: options["--audit"]!)
    let engine = try BrokerEngine(policies: options["--policies"], audit: audit, keychain: options["--keychain"])
    engine.serveControl(3)
    brokerLog("control socket closed; stopping")
    exit(0)
} catch {
    brokerLog("refused: \(error)")
    exit(1)
}
