#if os(Linux)
import Foundation
import Glibc
import Testing
@testable import KoalaResources

// L12A: a run's host processes on fixture /proc trees: the owner's identity,
// the parent and start checks, what counts as Koala's and what as the VM's,
// and the guest's shared memory counted once.

private let boot = "a047638b-f8c5-4b25-9aae-44b0bf6b4ae7"
private let kib: Int64 = 1024
private typealias Member = LinuxProcessSampler.Member

/// A fixture procfs. Each process has `stat`, `status` and its task's
/// `children`.
private struct FixtureProc {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l12a-\(UUID().uuidString)")
        try write("sys/kernel/random/boot_id", boot + "\n")
    }

    var sampler: LinuxProcessSampler { LinuxProcessSampler(proc: root.path, ticksPerSecond: 100) }

    /// `utime` and `stime` in ticks (100 a second); memory in kB.
    func process(
        _ pid: Int32, _ name: String, parent: Int32, start: UInt64 = 1000, utime: UInt64 = 0, stime: UInt64 = 0,
        anonKB: Int64 = 0, swapKB: Int64 = 0, shmemKB: Int64 = 0, children: [Int32] = []
    ) throws {
        // Fields 3–22, then a few more; comm may hold spaces and `)`.
        var fields = ["S", "\(parent)"] + Array(repeating: "0", count: 9) + ["\(utime)", "\(stime)"]
        fields += Array(repeating: "0", count: 6) + ["\(start)", "4096", "100"]
        try write("\(pid)/stat", "\(pid) (\(name)) " + fields.joined(separator: " ") + "\n")
        try write("\(pid)/status", """
            Name:\t\(name)
            VmRSS:\t\(anonKB + shmemKB) kB
            RssAnon:\t\(anonKB) kB
            RssFile:\t   512 kB
            RssShmem:\t\(shmemKB) kB
            VmSwap:\t\(swapKB) kB

            """)
        try write("\(pid)/task/\(pid)/children", children.map(String.init).joined(separator: " ") + (children.isEmpty ? "" : " "))
    }

    func write(_ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// The tree read on this host (L12A's record): the owner's launcher,
    /// the worker, and its network device, file share and hypervisor.
    static func run() throws -> FixtureProc {
        let proc = try FixtureProc()
        try proc.process(100, "koala-confine", parent: 1, start: 1000, utime: 5, stime: 20, anonKB: 76,
                         children: [101])
        try proc.process(101, "koala-manager", parent: 100, start: 1000, utime: 300, stime: 100, anonKB: 9200,
                         children: [102, 103, 104])
        try proc.process(102, "koala-net", parent: 101, start: 1002, utime: 2, stime: 3, anonKB: 2068,
                         shmemKB: 12592)
        try proc.process(103, "virtiofsd", parent: 101, start: 1004, utime: 2, stime: 2, anonKB: 164, shmemKB: 3624)
        try proc.process(104, "cloud-hyperviso", parent: 101, start: 1009, utime: 6000, stime: 600, anonKB: 1456,
                         swapKB: 8, shmemKB: 3_589_200)
        return proc
    }
}

@Test func aRunsTreeIsSplitIntoKoalasProcessesAndTheVM() throws {
    let proc = try FixtureProc.run()
    defer { proc.remove() }
    let run = try #require(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "\(boot):1000"))
    // The launcher and the worker are one member; memory is private only.
    let tick: Int64 = 10_000_000
    let worker = Member(role: "worker", memoryBytes: 9276 * kib, cpuNanoseconds: 425 * tick)
    let device = Member(role: "network-device", memoryBytes: 2068 * kib, cpuNanoseconds: 5 * tick)
    #expect(run.koala == [worker, device])
    // The guest's memory (shared) is counted once, from the hypervisor.
    let hypervisor = Member(role: "hypervisor", memoryBytes: 3_590_664 * kib, cpuNanoseconds: 6600 * tick)
    let share = Member(role: "file-share", memoryBytes: 164 * kib, cpuNanoseconds: 4 * tick)
    #expect(run.vm == [hypervisor, share])
}

@Test func anOwnerWhosePIDWasReusedIsNotMeasured() throws {
    let proc = try FixtureProc.run()
    defer { proc.remove() }
    // Another start time, another boot, a malformed identity, a missing process.
    #expect(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "\(boot):999") == nil)
    #expect(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "00000000-0000-0000-0000-000000000000:1000") == nil)
    #expect(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "1000") == nil)
    #expect(proc.sampler.run(ownerPID: 555, ownerStartIdentity: "\(boot):1000") == nil)
    #expect(proc.sampler.run(ownerPID: 0, ownerStartIdentity: "\(boot):1000") == nil)
}

@Test func aChildMustNameItsParentAndStartAfterIt() throws {
    let proc = try FixtureProc.run()
    defer { proc.remove() }
    // The worker lists 105 and 106: 105 is now another process's child (a
    // reused PID), 106 started before the worker, 107 has vanished.
    try proc.process(101, "koala-manager", parent: 100, start: 1000, utime: 300, stime: 100, anonKB: 9200,
                     children: [102, 103, 104, 105, 106, 107])
    try proc.process(105, "cloud-hyperviso", parent: 1, start: 2000, utime: 999, anonKB: 1, shmemKB: 999_999)
    try proc.process(106, "cloud-hyperviso", parent: 101, start: 10, utime: 999, anonKB: 1, shmemKB: 999_999)
    let run = try #require(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "\(boot):1000"))
    // Only the real hypervisor (104) is counted.
    let hypervisor = Member(role: "hypervisor", memoryBytes: 3_590_664 * kib, cpuNanoseconds: 6600 * 10_000_000)
    #expect(run.vm.first == hypervisor)
    #expect(run.vm.count == 2)
}

@Test func anUnknownDescendantCountsWithTheVMNeverWithKoala() throws {
    let proc = try FixtureProc.run()
    defer { proc.remove() }
    // A grandchild of the hypervisor, and a name with spaces and `)`.
    try proc.process(104, "cloud-hyperviso", parent: 101, start: 1009, utime: 6000, stime: 600, anonKB: 1456,
                     swapKB: 8, shmemKB: 3_589_200, children: [108])
    try proc.process(108, "sh ) koala-net", parent: 104, start: 1100, utime: 7, anonKB: 30, shmemKB: 50)
    let run = try #require(proc.sampler.run(ownerPID: 100, ownerStartIdentity: "\(boot):1000"))
    #expect(run.vm.last == .init(role: "other", memoryBytes: 30 * kib, cpuNanoseconds: 7 * 10_000_000))
    #expect(run.koala.map(\.role) == ["worker", "network-device"])
}

@Test func theWalkIsBoundedInDepthAndCount() throws {
    let proc = try FixtureProc()
    defer { proc.remove() }
    // A chain deeper than the limit: only maximumDepth levels are read.
    let depth = LinuxProcessSampler.maximumDepth + 3
    for level in 0...depth {
        let pid = Int32(200 + level)
        try proc.process(pid, level == 0 ? "koala-confine" : "x", parent: level == 0 ? 1 : pid - 1,
                         start: 1000, utime: 1, anonKB: 1, children: level < depth ? [pid + 1] : [])
    }
    let chain = try #require(proc.sampler.process(200))
    #expect(proc.sampler.descendants(of: chain).count == LinuxProcessSampler.maximumDepth)
    // A wide parent: at most maximumProcesses.
    let wide = (0..<(LinuxProcessSampler.maximumProcesses + 10)).map { Int32(400 + $0) }
    try proc.process(300, "koala-confine", parent: 1, start: 1000, anonKB: 1, children: wide)
    for pid in wide { try proc.process(pid, "x", parent: 300, start: 1000, anonKB: 1) }
    let parent = try #require(proc.sampler.process(300))
    #expect(proc.sampler.descendants(of: parent).count == LinuxProcessSampler.maximumProcesses)
}

@Test func theSessionHelperIsMeasuredOnlyAsTheManagersChild() throws {
    let proc = try FixtureProc()
    defer { proc.remove() }
    // The recorded PID is the helper's supervisor; koala-net is its child
    // (as read on KVM, L12A's record).
    try proc.process(50, "koala-confine", parent: 40, utime: 0, stime: 0, anonKB: 488, children: [52])
    try proc.process(52, "koala-net", parent: 50, start: 1001, utime: 30, stime: 10, anonKB: 10768)
    let helper = Member(role: "network-helper", memoryBytes: (488 + 10768) * kib, cpuNanoseconds: 40 * 10_000_000)
    #expect(proc.sampler.child(50, of: 40, role: "network-helper") == helper)
    #expect(proc.sampler.child(50, of: 41, role: "network-helper") == nil)
    #expect(proc.sampler.child(51, of: 40, role: "network-helper") == nil)
}

@Test func malformedProcFilesSkipTheProcess() throws {
    let proc = try FixtureProc()
    defer { proc.remove() }
    try proc.write("60/stat", "60 (short) S 1 2 3\n")
    try proc.write("60/status", "RssAnon:\t1 kB\n")
    #expect(proc.sampler.process(60) == nil)
    // A kernel thread or zombie: no memory lines.
    try proc.process(61, "k", parent: 2, anonKB: 0)
    try proc.write("61/status", "Name:\tk\n")
    #expect(proc.sampler.process(61) == nil)
    #expect(LinuxProcessSampler.statusBytes("RssAnon:\t-4 kB\n", "RssAnon") == nil)
    #expect(LinuxProcessSampler.statusBytes("RssAnon:\t4 MB\n", "RssAnon") == nil)
    #expect(LinuxProcessSampler.nanoseconds(ticks: .max, perSecond: 100) == .max)
}

@Test func thisProcessIsReadFromTheRealProc() throws {
    let sampler = LinuxProcessSampler()
    let me = try #require(sampler.process(getpid()))
    #expect(me.parent == getppid() && me.privateBytes > 0 && me.startTicks > 0)
}
#endif
