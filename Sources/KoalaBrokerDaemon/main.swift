// koala-broker (B01A1): the policy-driven credential broker. The manager starts
// it with its control socket on FD 3; it exits when that socket closes.
//
//   koala-broker --policies DIR --audit FILE [--keychain PATH]

import Darwin
import Foundation
import KoalaBroker

var arguments = Array(CommandLine.arguments.dropFirst())
var options: [String: String] = [:]
while arguments.count >= 2, ["--policies", "--audit", "--keychain"].contains(arguments[0]) {
    options[arguments[0]] = arguments[1]
    arguments.removeFirst(2)
}
guard arguments.isEmpty, let policies = options["--policies"], let audit = options["--audit"],
      policies.hasPrefix("/"), audit.hasPrefix("/") else {
    brokerLog("usage: koala-broker --policies /DIR --audit /FILE [--keychain /PATH]")
    exit(2)
}
var control = stat()
guard fstat(3, &control) == 0, control.st_mode & S_IFMT == S_IFSOCK else {
    brokerLog("refused: FD 3 must be the manager control socket")
    exit(2)
}
_ = fcntl(3, F_SETFD, FD_CLOEXEC)
signal(SIGPIPE, SIG_IGN)
var files = rlimit()
if getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 4096 {
    files.rlim_cur = min(4096, files.rlim_max)
    setrlimit(RLIMIT_NOFILE, &files)
}
do {
    let engine = try BrokerEngine(policies: policies, auditPath: audit, keychain: options["--keychain"])
    engine.serveControl(3)
    brokerLog("control socket closed; stopping")
    exit(0)
} catch {
    brokerLog("refused: \(error)")
    exit(1)
}
