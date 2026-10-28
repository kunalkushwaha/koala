import Darwin
import Foundation

public struct DarwinResourceSampler: HostResourceSampling {
    private let pressureLevel: @Sendable () -> Int32?

    /// `pressureLevel` reads the kernel's current level; tests inject one.
    public init(pressureLevel: @escaping @Sendable () -> Int32? = DarwinResourceSampler.kernelPressureLevel) {
        self.pressureLevel = pressureLevel
    }

    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    public static func kernelPressureLevel() -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size else { return nil }
        return value
    }

    /// W10C: the level as it is now. The last dispatch event (`fallback`) is
    /// used only when the kernel's level is unavailable, so a missed "back to
    /// normal" event can no longer hold admission at warning.
    public static func memoryPressure(level: Int32?, fallback: MemoryPressureSignal) -> MemoryPressureSignal {
        switch level {
        case 1: .normal
        case 2: .warning
        case 4: .critical
        default: fallback
        }
    }

    public func sample(
        root: URL, pressure: MemoryPressureSignal = .normal
    ) throws -> HostResourceSample {
        let now = Date()
        let physical = try physicalMemory()
        let available = try availableMemory()
        let filesystem = try filesystemMetrics(root)
        return HostResourceSample(
            sampledAt: now, physicalMemoryBytes: physical,
            availableMemoryBytes: available,
            memoryPressure: Self.memoryPressure(level: pressureLevel(), fallback: pressure),
            filesystemCapacityBytes: filesystem.capacity,
            filesystemAvailableBytes: filesystem.available,
            filesystemDevice: filesystem.device)
    }

    public func processIdentity(pid: Int32) throws -> ProcessIdentity {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard read == size else {
            throw ResourceAdmissionError.invalidSample("process identity unavailable")
        }
        return ProcessIdentity(
            pid: pid, startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec)
    }

    /// W17A: `rusage_info`'s CPU times are in Mach absolute-time ticks, not
    /// nanoseconds (125/3 ns each on Apple silicon, 1 on Intel). Nil when the
    /// value doesn't fit.
    public static func nanoseconds(machTicks: UInt64, timebase: mach_timebase_info_data_t = machTimebase) -> Int64? {
        guard timebase.denom > 0 else { return nil }
        let (high, low) = machTicks.multipliedFullWidth(by: UInt64(timebase.numer))
        guard high < UInt64(timebase.denom) else { return nil }
        let (quotient, _) = UInt64(timebase.denom).dividingFullWidth((high, low))
        return Int64(exactly: quotient)
    }

    public static let machTimebase: mach_timebase_info_data_t = {
        var value = mach_timebase_info_data_t()
        return mach_timebase_info(&value) == KERN_SUCCESS ? value : mach_timebase_info_data_t(numer: 0, denom: 0)
    }()

    public func processMetrics(
        identity: ProcessIdentity, source: String, sampledAt: Date = Date()
    ) -> ProcessResourceMetrics {
        let unavailable: (String) -> ProcessResourceMetrics = { reason in
            ProcessResourceMetrics(
                physicalFootprint: .unavailable(
                    unit: "bytes", sampledAt: sampledAt, source: source, reason: reason),
                userCPUTime: .unavailable(
                    unit: "nanoseconds", sampledAt: sampledAt, source: source, reason: reason),
                systemCPUTime: .unavailable(
                    unit: "nanoseconds", sampledAt: sampledAt, source: source, reason: reason))
        }
        guard let current = try? processIdentity(pid: identity.pid), current == identity else {
            return unavailable("process identity mismatch")
        }
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(identity.pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0,
              let footprint = Int64(exactly: usage.ri_phys_footprint),
              let user = Self.nanoseconds(machTicks: usage.ri_user_time),
              let system = Self.nanoseconds(machTicks: usage.ri_system_time) else {
            return unavailable("proc_pid_rusage unavailable")
        }
        guard let after = try? processIdentity(pid: identity.pid), after == identity else {
            return unavailable("process identity changed during sampling")
        }
        return ProcessResourceMetrics(
            physicalFootprint: ResourceMetric(
                value: footprint, unit: "bytes", provenance: .hostObserved,
                sampledAt: sampledAt, source: source),
            userCPUTime: ResourceMetric(
                value: user, unit: "nanoseconds", provenance: .hostObserved,
                sampledAt: sampledAt, source: source),
            systemCPUTime: ResourceMetric(
                value: system, unit: "nanoseconds", provenance: .hostObserved,
                sampledAt: sampledAt, source: source))
    }

    public func fileMetrics(
        at url: URL, beneath trustedRoot: URL, sampledAt: Date = Date()
    ) throws -> FileResourceMetrics {
        let root = trustedRoot.resolvingSymlinksInPath().standardizedFileURL
        let standardized = url.standardizedFileURL
        let parent = standardized.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard parent.path == root.path || parent.path.hasPrefix(prefix) else {
            throw ResourceAdmissionError.invalidSample("file is outside trusted root")
        }
        let finalURL = parent.appendingPathComponent(standardized.lastPathComponent)
        let descriptor = open(finalURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ResourceAdmissionError.invalidSample("file open failed: \(errno)")
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ResourceAdmissionError.invalidSample("file stat failed: \(errno)")
        }
        let logical = Int64(status.st_size)
        let (allocated, overflow) = Int64(status.st_blocks).multipliedReportingOverflow(by: 512)
        guard !overflow, logical >= 0, allocated >= 0 else {
            throw ResourceAdmissionError.arithmeticOverflow
        }
        return FileResourceMetrics(
            logicalBytes: ResourceMetric(
                value: logical, unit: "bytes", provenance: .hostObserved,
                sampledAt: sampledAt, source: "fstat.st_size"),
            allocatedBytes: ResourceMetric(
                value: allocated, unit: "bytes", provenance: .hostObserved,
                sampledAt: sampledAt, source: "fstat.st_blocks*512"),
            device: UInt64(status.st_dev))
    }

    private func physicalMemory() throws -> Int64 {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &value, &size, nil, 0) == 0,
              let result = Int64(exactly: value) else {
            throw ResourceAdmissionError.invalidSample("hw.memsize unavailable")
        }
        return result
    }

    private func availableMemory() throws -> Int64 {
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            throw ResourceAdmissionError.invalidSample("host_statistics64 unavailable")
        }
        let pages = UInt64(statistics.free_count)
            + UInt64(statistics.inactive_count)
            + UInt64(statistics.speculative_count)
            + UInt64(statistics.purgeable_count)
        let (bytes, overflow) = pages.multipliedReportingOverflow(by: UInt64(getpagesize()))
        guard !overflow, let resultBytes = Int64(exactly: bytes) else {
            throw ResourceAdmissionError.arithmeticOverflow
        }
        return resultBytes
    }

    private func filesystemMetrics(_ root: URL) throws -> (
        capacity: Int64, available: Int64, device: UInt64
    ) {
        var filesystem = statfs()
        guard statfs(root.path, &filesystem) == 0 else {
            throw ResourceAdmissionError.invalidSample("statfs failed: \(errno)")
        }
        let blockSize = Int64(filesystem.f_bsize)
        let (capacity, capacityOverflow) = Int64(filesystem.f_blocks)
            .multipliedReportingOverflow(by: blockSize)
        let (available, availableOverflow) = Int64(filesystem.f_bavail)
            .multipliedReportingOverflow(by: blockSize)
        var status = stat()
        guard !capacityOverflow, !availableOverflow,
              capacity > 0, available >= 0,
              stat(root.path, &status) == 0 else {
            throw ResourceAdmissionError.invalidSample("filesystem values unavailable")
        }
        return (capacity, available, UInt64(status.st_dev))
    }
}
