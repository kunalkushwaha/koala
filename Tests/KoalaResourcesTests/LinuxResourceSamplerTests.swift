#if os(Linux)
import Foundation
import Glibc
import KoalaCore
import Testing
@testable import KoalaResources

// L06B: the Linux sampler, on the real host and on fixture /proc and cgroup
// trees (limits, PSI levels and failures).

private func scratch(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-l06b-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let gib: Int64 = 1 << 30

/// A fixture host: `proc/` and `cgroup/` under one directory.
private struct FixtureHost {
    let root: URL
    var proc: URL { root.appendingPathComponent("proc") }
    var cgroup: URL { root.appendingPathComponent("cgroup") }
    var sampler: LinuxResourceSampler { LinuxResourceSampler(proc: proc.path, cgroupRoot: cgroup.path) }

    init(totalKB: Int64 = 16 * 1024 * 1024, availableKB: Int64 = 8 * 1024 * 1024,
         cgroupPath: String = "/user.slice/koala.service",
         hostPSI: String? = psi(some: 0, full: 0)) throws {
        root = try scratch("host")
        try write("proc/meminfo", """
            MemTotal:       \(totalKB) kB
            MemFree:         1000 kB
            MemAvailable:   \(availableKB) kB
            Buffers:          100 kB

            """)
        try write("proc/self/cgroup", "0::\(cgroupPath)\n")
        if let hostPSI { try write("proc/pressure/memory", hostPSI) }
        try FileManager.default.createDirectory(
            at: cgroup.appendingPathComponent(String(cgroupPath.dropFirst())), withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func psi(some: Double, full: Double) -> String {
    """
    some avg10=\(String(format: "%.2f", some)) avg60=0.00 avg300=0.00 total=1
    full avg10=\(String(format: "%.2f", full)) avg60=0.00 avg300=0.00 total=1

    """
}

@Test func realHostSampleIsSane() throws {
    let directory = try scratch("real")
    defer { try? FileManager.default.removeItem(at: directory) }
    let sample = try LinuxResourceSampler().sample(root: directory, pressure: .normal)
    var status = stat()
    #expect(stat(directory.path, &status) == 0)
    #expect(sample.physicalMemoryBytes > 0)
    #expect(sample.availableMemoryBytes >= 0 && sample.availableMemoryBytes <= sample.physicalMemoryBytes)
    #expect(sample.filesystemCapacityBytes > 0)
    #expect(sample.filesystemAvailableBytes <= sample.filesystemCapacityBytes)
    #expect(sample.filesystemDevice == UInt64(status.st_dev))
    // Koala's Linux floor (kernel 6.12, Ubuntu's kernels) has PSI.
    #expect(sample.memoryPressure != .unavailable)
    #expect(Date().timeIntervalSince(sample.sampledAt) < 5)
}

@Test func noCgroupLimitUsesTheHostsMemory() throws {
    let host = try FixtureHost()
    defer { host.remove() }
    try host.write("cgroup/user.slice/koala.service/memory.max", "max\n")
    let memory = try host.sampler.memory()
    #expect(memory.physical == 16 * gib && memory.available == 8 * gib)
}

@Test func theSmallestCgroupLimitOnThePathIsTheBudget() throws {
    let host = try FixtureHost()
    defer { host.remove() }
    try host.write("cgroup/user.slice/koala.service/memory.max", "max\n")
    try host.write("cgroup/user.slice/memory.max", "\(4 * gib)\n")
    try host.write("cgroup/user.slice/memory.current", "\(3 * gib)\n")
    var memory = try host.sampler.memory()
    #expect(memory.physical == 4 * gib && memory.available == 1 * gib)

    // A tighter inner limit wins, with its own usage.
    try host.write("cgroup/user.slice/koala.service/memory.max", "\(2 * gib)\n")
    try host.write("cgroup/user.slice/koala.service/memory.current", "\(gib / 2)\n")
    memory = try host.sampler.memory()
    #expect(memory.physical == 2 * gib && memory.available == gib + gib / 2)

    // Usage above the limit is no headroom, never negative.
    try host.write("cgroup/user.slice/koala.service/memory.current", "\(3 * gib)\n")
    memory = try host.sampler.memory()
    #expect(memory.physical == 2 * gib && memory.available == 0)
}

@Test func availableIsCappedByTheHostsAvailable() throws {
    let host = try FixtureHost(availableKB: 512 * 1024)
    defer { host.remove() }
    try host.write("cgroup/user.slice/memory.max", "\(4 * gib)\n")
    try host.write("cgroup/user.slice/memory.current", "0\n")
    #expect(try host.sampler.memory().available == gib / 2)
}

@Test func aCgroupPathThatClimbsOutIsIgnored() throws {
    let host = try FixtureHost(cgroupPath: "/../outside")
    defer { host.remove() }
    try host.write("outside/memory.max", "\(gib)\n")
    #expect(host.sampler.cgroupPath() == nil)
    #expect(try host.sampler.memory().physical == 16 * gib)
}

@Test func malformedOrMissingMeminfoRefuses() throws {
    let host = try FixtureHost()
    defer { host.remove() }
    for text in ["", "MemTotal: lots kB\nMemAvailable: 1 kB\n", "MemTotal: 0 kB\nMemAvailable: 0 kB\n",
                 "MemTotal: 100 kB\n", "MemTotal: 9223372036854775807 kB\nMemAvailable: 1 kB\n"] {
        try host.write("proc/meminfo", text)
        #expect(throws: ResourceAdmissionError.invalidSample("/proc/meminfo unavailable")) {
            _ = try host.sampler.sample(root: host.root, pressure: .normal)
        }
    }
    try FileManager.default.removeItem(at: host.proc.appendingPathComponent("meminfo"))
    #expect(throws: ResourceAdmissionError.invalidSample("/proc/meminfo unavailable")) {
        _ = try host.sampler.sample(root: host.root, pressure: .normal)
    }
}

@Test func psiLevelsAndThresholds() {
    #expect(LinuxResourceSampler.pressure(psi(some: 0, full: 0)) == .normal)
    #expect(LinuxResourceSampler.pressure(psi(some: 9.99, full: 9.99)) == .normal)
    #expect(LinuxResourceSampler.pressure(psi(some: 10, full: 0)) == .warning)
    #expect(LinuxResourceSampler.pressure(psi(some: 50, full: 9.99)) == .warning)
    #expect(LinuxResourceSampler.pressure(psi(some: 10, full: 10)) == .critical)
    #expect(LinuxResourceSampler.pressure("") == nil)
    #expect(LinuxResourceSampler.pressure("some avg10=1.00 avg60=0 avg300=0 total=0\n") == nil)
    #expect(LinuxResourceSampler.pressure("some avg10=x\nfull avg10=0.00\n") == nil)
    #expect(LinuxResourceSampler.pressure("some avg10=nan\nfull avg10=0.00\n") == nil)
    #expect(LinuxResourceSampler.pressure("some avg10=-1\nfull avg10=0.00\n") == nil)
}

@Test func theWorseOfTheCgroupAndTheHostCounts() throws {
    let host = try FixtureHost(hostPSI: psi(some: 0, full: 0))
    defer { host.remove() }
    #expect(host.sampler.memoryPressure() == .normal)  // no cgroup file: the host's
    try host.write("cgroup/user.slice/koala.service/memory.pressure", psi(some: 20, full: 0))
    #expect(host.sampler.memoryPressure() == .warning)
    try host.write("proc/pressure/memory", psi(some: 30, full: 30))
    #expect(host.sampler.memoryPressure() == .critical)
    // A malformed cgroup file falls back to the host's.
    try host.write("cgroup/user.slice/koala.service/memory.pressure", "garbage")
    #expect(host.sampler.memoryPressure() == .critical)
}

@Test func withoutTheHostsPSIPressureIsUnavailable() throws {
    let host = try FixtureHost(hostPSI: nil)
    defer { host.remove() }
    try host.write("cgroup/user.slice/koala.service/memory.pressure", psi(some: 0, full: 0))
    #expect(host.sampler.memoryPressure() == .unavailable)
    try host.write("proc/pressure/memory", "garbage")
    #expect(host.sampler.memoryPressure() == .unavailable)
}

private func admissionBudget() -> ResourceBudget {
    ResourceBudget(
        minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 1,
        minimumDiskReserveBytes: 0, diskReservePercent: 1,
        leanOverheadBytes: 100, fullOverheadBytes: 200,
        jobGrowthBytes: 100, persistentGrowthBytes: 200,
        maximumConcurrentStarts: 2, maximumConcurrentPreparations: 2,
        sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 1, pressureStopDeadlineSeconds: 1)
}

private struct NoResponder: PressureResponding {
    func requestStop(run: LiveRunReservation, reason: PressureReason, deadline: Date) async -> PressureStopResult {
        .terminationUncertain
    }
}

private func admit(_ sampler: LinuxResourceSampler, root directory: URL) async throws {
    let store = try StateStore(root: directory)
    _ = try await store.createVM(VMCreation(
        id: "vm-1", name: "vm-1", mode: .job, cleanupPolicy: .remove,
        normalizedSpec: Data("{\"id\":\"vm-1\"}".utf8), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1", operationID: "create-vm-1",
        createdAt: "2026-10-21T00:00:00Z"))
    try await store.markVMStopped("vm-1")
    let controller = try ResourceAdmissionController(
        store: store, root: directory, sampler: sampler, responder: NoResponder(), budget: admissionBudget())
    var status = stat()
    #expect(stat(directory.path, &status) == 0)
    _ = try await controller.admitRun(RunCreation(
        id: "run-1", vmID: "vm-1", operationID: "start-vm-1", ownerInstanceID: "manager",
        createdAt: "2026-10-21T00:00:01Z", leases: [], reservations: [
            RunReservation(id: "guest-1", kind: .guestMemory, bytes: 1 << 20),
            RunReservation(id: "overhead-1", kind: .hostOverhead, bytes: 100),
            RunReservation(id: "growth-1", kind: .diskGrowth, bytes: 100),
        ]), expectedFilesystemDevice: UInt64(status.st_dev))
}

/// Admission on Linux admits with a real sample (before L06B it refused all).
@Test func admissionAdmitsWithTheRealHostSample() async throws {
    let directory = try scratch("admit")
    defer { try? FileManager.default.removeItem(at: directory) }
    try await admit(LinuxResourceSampler(), root: directory)
}

/// Critical PSI refuses a new run, in the words the user sees.
@Test func criticalPSIRefusesAdmission() async throws {
    let host = try FixtureHost(hostPSI: psi(some: 40, full: 25))
    defer { host.remove() }
    let directory = host.root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    await #expect(throws: ResourceAdmissionError.pressure(.critical, cause: "Linux memory pressure (PSI) is critical")) {
        try await admit(host.sampler, root: directory)
    }
}
#endif
