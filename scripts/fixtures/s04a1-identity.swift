// S04A1: each PID's start identity, exactly as the manager records it
// (`DarwinWorkerProcessIdentityReader`: proc_pidinfo PROC_PIDTBSDINFO,
// "sec:usec"). Prints `PID IDENTITY`, or `PID gone`.
// L08E1: on Linux, as `LinuxWorkerProcessIdentityReader` records it:
// `BOOT_ID:STARTTIME`, /proc/PID/stat field 22 counted after the last `)`.
#if canImport(Darwin)
import Darwin

for argument in CommandLine.arguments.dropFirst() {
    guard let pid = Int32(argument), pid > 0 else { continue }
    var information = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.size
    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, Int32(size)) == size {
        print("\(pid) \(information.pbi_start_tvsec):\(information.pbi_start_tvusec)")
    } else {
        print("\(pid) gone")
    }
}
#else
import Foundation

let boot = (try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8))?
    .trimmingCharacters(in: .whitespacesAndNewlines)
for argument in CommandLine.arguments.dropFirst() {
    guard let pid = Int32(argument), pid > 0 else { continue }
    guard let boot, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
          let close = stat.lastIndex(of: ")") else {
        print("\(pid) gone")
        continue
    }
    let fields = stat[stat.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
    if fields.count > 19, let start = UInt64(fields[19]) {
        print("\(pid) \(boot):\(start)")
    } else {
        print("\(pid) gone")
    }
}
#endif
