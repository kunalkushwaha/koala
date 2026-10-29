#if os(Linux)
import Foundation
import Glibc

/// L12A: what a run's host processes use on Linux, read from procfs.
///
/// - CPU is `/proc/PID/stat`'s `utime + stime` (every thread), in clock
///   ticks.
/// - Memory is from `/proc/PID/status`: private is `RssAnon + VmSwap`,
///   shared is `RssShmem`. The guest's memory is a shared mapping that the
///   hypervisor, the network device and the file share all map, so it is
///   counted once, from the hypervisor.
/// - The processes are non-dumpable (L09D), so `smaps_rollup` and `exe` may
///   be refused; `stat` and `status` are always readable.
public struct LinuxProcessSampler: Sendable {
    /// One process's figures, read from its `stat` and `status`.
    public struct Process: Equatable, Sendable {
        public let pid: Int32
        public let parent: Int32
        /// `comm`: at most 15 bytes, set by the process itself.
        public let name: String
        /// Clock ticks after boot (field 22).
        public let startTicks: UInt64
        public let cpuNanoseconds: Int64
        public let privateBytes: Int64
        public let sharedBytes: Int64
    }

    /// Where a figure counts: Koala's processes, or the VM itself.
    public struct Member: Equatable, Sendable {
        public let role: String
        public let memoryBytes: Int64
        public let cpuNanoseconds: Int64
        public init(role: String, memoryBytes: Int64, cpuNanoseconds: Int64) {
            self.role = role; self.memoryBytes = memoryBytes; self.cpuNanoseconds = cpuNanoseconds
        }
    }

    /// A run's processes, split into Koala's (`worker`, `network-device`)
    /// and the VM's (`hypervisor`, `file-share`, `other`), one member per
    /// role that has a process.
    public struct Run: Equatable, Sendable {
        public let koala: [Member]
        public let vm: [Member]
    }

    public static let maximumDepth = 4
    public static let maximumProcesses = 64

    private let proc: String
    private let ticksPerSecond: Int64

    /// `proc` is the procfs mount; tests pass a fixture tree.
    public init(proc: String = "/proc", ticksPerSecond: Int64 = Int64(sysconf(Int32(_SC_CLK_TCK)))) {
        self.proc = proc
        self.ticksPerSecond = ticksPerSecond > 0 ? ticksPerSecond : 100
    }

    // MARK: A run

    /// The run whose owner is `ownerPID`, recorded as `BOOT_ID:STARTTIME`
    /// (`LinuxWorkerProcessIdentityReader`). `nil` when the owner is gone or
    /// its PID now names another process; then nothing of the run is read.
    public func run(ownerPID: Int32, ownerStartIdentity: String) -> Run? {
        guard let owner = owner(ownerPID, ownerStartIdentity) else { return nil }
        let tree = [owner] + descendants(of: owner)
        // The owner checked again: a sample that spans its exit is discarded.
        guard self.owner(ownerPID, ownerStartIdentity) != nil else { return nil }
        var koala: [String: Member] = [:]
        var vm: [String: Member] = [:]
        // Shared pages are counted once, from the hypervisor.
        for process in tree {
            let (isKoala, role) = Self.classify(process.name)
            let memory = role == "hypervisor"
                ? process.privateBytes.addingClamped(process.sharedBytes) : process.privateBytes
            let member = Member(role: role, memoryBytes: memory, cpuNanoseconds: process.cpuNanoseconds)
            if isKoala { koala[role] = koala[role].map { $0 + member } ?? member }
            else { vm[role] = vm[role].map { $0 + member } ?? member }
        }
        return Run(koala: Self.ordered(koala, ["worker", "network-device"]),
                   vm: Self.ordered(vm, ["hypervisor", "file-share", "other"]))
    }

    /// The session helper and its descendants, measured only while it is
    /// `parent`'s child. The recorded PID is its supervisor
    /// (`koala-confine`), and `koala-net` is that supervisor's child.
    public func child(_ pid: Int32, of parent: Int32, role: String) -> Member? {
        guard let process = process(pid), process.parent == parent else { return nil }
        return ([process] + descendants(of: process))
            .map { Member(role: role, memoryBytes: $0.privateBytes, cpuNanoseconds: $0.cpuNanoseconds) }
            .reduce(Member(role: role, memoryBytes: 0, cpuNanoseconds: 0), +)
    }

    /// Where a descendant counts, by its `comm`. The worker's launcher and
    /// the worker are Koala's, as is `koala-net`; Cloud Hypervisor
    /// (`comm` is truncated to 15 bytes) and `virtiofsd` are the VM's. Any
    /// other process counts with the VM, never with Koala.
    static func classify(_ name: String) -> (koala: Bool, role: String) {
        switch name {
        case "koala-confine", "koala-manager": (true, "worker")
        case "koala-net": (true, "network-device")
        case "cloud-hyperviso", "cloud-hypervisor": (false, "hypervisor")
        case "virtiofsd": (false, "file-share")
        default: (false, "other")
        }
    }

    static func ordered(_ members: [String: Member], _ roles: [String]) -> [Member] {
        roles.compactMap { members[$0] }
    }

    private func owner(_ pid: Int32, _ identity: String) -> Process? {
        let parts = identity.split(separator: ":", omittingEmptySubsequences: false)
        guard pid > 0, parts.count == 2, let start = UInt64(parts[1]),
              let boot = Self.read("\(proc)/sys/kernel/random/boot_id")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !boot.isEmpty, boot == parts[0],
              let process = process(pid), process.startTicks == start else { return nil }
        return process
    }

    // MARK: The tree

    /// The descendants of `root`, breadth first. A child is used only if its
    /// own `stat` names its parent and it started no earlier, so a PID reused
    /// between the two reads is skipped.
    public func descendants(of root: Process) -> [Process] {
        var result: [Process] = []
        var level = [root]
        var seen: Set<Int32> = [root.pid]
        for _ in 0..<Self.maximumDepth {
            var next: [Process] = []
            for parent in level {
                for pid in children(of: parent.pid) where !seen.contains(pid) {
                    guard result.count < Self.maximumProcesses else { return result }
                    seen.insert(pid)
                    guard let child = process(pid), child.parent == parent.pid,
                          child.startTicks >= parent.startTicks else { continue }
                    result.append(child)
                    next.append(child)
                }
            }
            if next.isEmpty { break }
            level = next
        }
        return result
    }

    /// `/proc/PID/task/*/children`: a child is listed under the thread that
    /// started it.
    func children(of pid: Int32) -> [Int32] {
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "\(proc)/\(pid)/task")) ?? []
        var result: [Int32] = []
        for task in tasks.sorted() where Int32(task) != nil {
            guard let text = Self.read("\(proc)/\(pid)/task/\(task)/children") else { continue }
            result += text.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int32($0) }.filter { $0 > 0 }
        }
        return result
    }

    // MARK: One process

    public func process(_ pid: Int32) -> Process? {
        guard pid > 0, let stat = Self.read("\(proc)/\(pid)/stat"),
              let fields = Self.statFields(stat),
              let status = Self.read("\(proc)/\(pid)/status") else { return nil }
        let anon = Self.statusBytes(status, "RssAnon")
        let swap = Self.statusBytes(status, "VmSwap") ?? 0
        let shared = Self.statusBytes(status, "RssShmem") ?? 0
        // A kernel thread or a zombie has no memory figures.
        guard let anon else { return nil }
        let (ticks, overflow) = fields.utime.addingReportingOverflow(fields.stime)
        guard !overflow else { return nil }
        return Process(
            pid: pid, parent: fields.parent, name: fields.name, startTicks: fields.start,
            cpuNanoseconds: Self.nanoseconds(ticks: ticks, perSecond: ticksPerSecond),
            privateBytes: anon.addingClamped(swap), sharedBytes: shared)
    }

    /// `comm` (field 2) and, counted after its last `)`, fields 4, 14, 15
    /// and 22.
    static func statFields(_ stat: String) -> (name: String, parent: Int32, utime: UInt64, stime: UInt64, start: UInt64)? {
        guard let open = stat.firstIndex(of: "("), let close = stat.lastIndex(of: ")"), open < close else { return nil }
        let name = String(stat[stat.index(after: open)..<close])
        let fields = stat[stat.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // After `)`, field 3 (state) is index 0: field N is index N - 3.
        guard fields.count > 19, let parent = Int32(fields[1]), let utime = UInt64(fields[11]),
              let stime = UInt64(fields[12]), let start = UInt64(fields[19]) else { return nil }
        return (name, parent, utime, stime, start)
    }

    /// A `/proc/PID/status` value in bytes (the file gives kB).
    static func statusBytes(_ text: String, _ key: String) -> Int64? {
        for line in text.split(separator: "\n") where line.hasPrefix("\(key):") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 3, parts[2] == "kB", let kilobytes = Int64(parts[1]), kilobytes >= 0 else { return nil }
            let (bytes, overflow) = kilobytes.multipliedReportingOverflow(by: 1024)
            return overflow ? nil : bytes
        }
        return nil
    }

    static func nanoseconds(ticks: UInt64, perSecond: Int64) -> Int64 {
        let perTick = UInt64(1_000_000_000 / perSecond)
        let (value, overflow) = ticks.multipliedReportingOverflow(by: perTick)
        return overflow || value > UInt64(Int64.max) ? Int64.max : Int64(value)
    }

    static func read(_ path: String) -> String? { LinuxResourceSampler.read(path) }
}

extension LinuxProcessSampler.Member {
    static func + (lhs: Self, rhs: Self) -> Self {
        Self(role: lhs.role, memoryBytes: lhs.memoryBytes.addingClamped(rhs.memoryBytes),
             cpuNanoseconds: lhs.cpuNanoseconds.addingClamped(rhs.cpuNanoseconds))
    }
}

private extension Int64 {
    func addingClamped(_ other: Int64) -> Int64 {
        let (value, overflow) = addingReportingOverflow(other)
        return overflow ? .max : value
    }
}
#endif
