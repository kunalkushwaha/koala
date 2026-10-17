// S04A1: each PID's start identity, exactly as the manager records it
// (`DarwinWorkerProcessIdentityReader`: proc_pidinfo PROC_PIDTBSDINFO,
// "sec:usec"). Prints `PID IDENTITY`, or `PID gone`.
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
