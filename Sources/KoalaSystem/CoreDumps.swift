// L09D: helper core dumps off (design: "Disable helper core dumps in
// distribution"). On Linux a crash's core goes to the system's handler
// (systemd-coredump or apport, through a pipe that ignores RLIMIT_CORE),
// which keeps it and records the process's environment and maps. So:
// - the manager, the broker, the image extractor, koala-net's session and the
//   CLI are not dumpable (PR_SET_DUMPABLE 0): the kernel writes no core;
// - the worker, and the cloud-hypervisor, virtiofsd and koala-net device under
//   it, must stay dumpable, because their supervising koala-confine reads
//   their connect calls (pidfd_getfd, process_vm_readv) and the manager reads
//   the worker's executable, which need ptrace access to them. They inherit
//   the manager's coredump_filter 0 and RLIMIT_CORE 0: a core holds their
//   registers, never their memory (the guest's RAM included).
#if os(Linux)
import CKoalaSystem
import Foundation

public enum CoreDumps {
    /// What this process keeps: `.none` (not dumpable) or `.registersOnly`.
    public enum Policy: Sendable { case none, registersOnly }

    /// Applies `policy` to this process; RLIMIT_CORE and coredump_filter
    /// pass to its children. `inherited` skips the two inherited steps (a
    /// helper already confined, whose Landlock may not allow writing
    /// /proc/self/coredump_filter: it inherited both from the manager).
    public static func off(_ policy: Policy, inherited: Bool = false) throws {
        let steps: Int32 = (inherited ? 0 : 3) | (policy == .none ? 4 : 0)
        let result = koala_core_dumps_off(steps)
        guard result == 0 else {
            throw ConfinementError(description: "cannot turn core dumps off: \(String(cString: strerror(-result)))")
        }
    }

    /// Whether this process may be dumped.
    public static var dumpable: Bool { koala_dumpable() == 1 }
}
#endif
