#if os(Linux)
import Foundation
import Glibc

/// L06B: the host's memory, memory pressure and disk on Linux.
///
/// - Physical memory is `MemTotal`, capped by the smallest cgroup v2
///   `memory.max` from the manager's cgroup up to the root, so a limited
///   systemd unit or slice is the budget. Available memory is `MemAvailable`,
///   capped by that cgroup's `memory.max - memory.current`.
/// - Pressure comes from PSI: the worse of the manager's cgroup
///   `memory.pressure` and the host's `/proc/pressure/memory`. `critical`
///   when `full avg10` reaches `criticalFullAvg10`, else `warning` when
///   `some avg10` reaches `warningSomeAvg10`. Without the host's PSI the
///   level is `unavailable`, which admission treats as not safe.
/// - Disk is `statvfs` and `stat` of the storage root (macOS: `statfs`).
public struct LinuxResourceSampler: HostResourceSampling {
    public static let warningSomeAvg10 = 10.0
    public static let criticalFullAvg10 = 10.0

    private let proc: String
    private let cgroupRoot: String

    /// `proc` and `cgroupRoot` are the procfs and cgroup2 mounts; tests pass
    /// fixture trees.
    public init(proc: String = "/proc", cgroupRoot: String = "/sys/fs/cgroup") {
        self.proc = proc
        self.cgroupRoot = cgroupRoot
    }

    public func sample(root: URL, pressure: MemoryPressureSignal = .normal) throws -> HostResourceSample {
        let now = Date()
        let memory = try memory()
        let filesystem = try Self.filesystem(root)
        return HostResourceSample(
            sampledAt: now, physicalMemoryBytes: memory.physical, availableMemoryBytes: memory.available,
            memoryPressure: memoryPressure(), filesystemCapacityBytes: filesystem.capacity,
            filesystemAvailableBytes: filesystem.available, filesystemDevice: filesystem.device)
    }

    // MARK: Memory

    func memory() throws -> (physical: Int64, available: Int64) {
        guard let text = Self.read("\(proc)/meminfo"),
              let total = Self.meminfo(text, "MemTotal"), total > 0,
              let available = Self.meminfo(text, "MemAvailable"), available >= 0 else {
            throw ResourceAdmissionError.invalidSample("/proc/meminfo unavailable")
        }
        guard let limit = cgroupLimit() else { return (total, min(available, total)) }
        let headroom = max(0, limit.max - limit.current)
        return (min(total, limit.max), min(available, headroom, total))
    }

    /// A `/proc/meminfo` value in bytes (the file gives kB).
    static func meminfo(_ text: String, _ key: String) -> Int64? {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 3, parts[0] == "\(key):", parts[2] == "kB",
                  let kilobytes = Int64(parts[1]) else { continue }
            let (bytes, overflow) = kilobytes.multipliedReportingOverflow(by: 1024)
            return overflow ? nil : bytes
        }
        return nil
    }

    /// The manager's cgroup path, from the unified (`0::`) line.
    func cgroupPath() -> String? {
        guard let text = Self.read("\(proc)/self/cgroup") else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("0::/") {
            let path = String(line.dropFirst(3))
            guard !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
            return path
        }
        return nil
    }

    /// The smallest `memory.max` on the path from the manager's cgroup to the
    /// root, with that cgroup's `memory.current`. `nil` when none is limited.
    func cgroupLimit() -> (max: Int64, current: Int64)? {
        guard let path = cgroupPath() else { return nil }
        var components = path.split(separator: "/").map(String.init)
        var best: (max: Int64, current: Int64)?
        while true {
            let directory = ([cgroupRoot] + components).joined(separator: "/")
            if let raw = Self.read("\(directory)/memory.max")?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw != "max", let limit = Int64(raw), limit >= 0, best.map({ limit < $0.max }) ?? true {
                let current = Self.read("\(directory)/memory.current")
                    .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? limit
                best = (limit, current)
            }
            if components.isEmpty { break }
            components.removeLast()
        }
        return best
    }

    // MARK: Pressure

    func memoryPressure() -> MemoryPressureSignal {
        guard let host = Self.read("\(proc)/pressure/memory").flatMap(Self.pressure) else { return .unavailable }
        guard let path = cgroupPath(), path != "/",
              let own = Self.read(([cgroupRoot] + path.split(separator: "/").map(String.init))
                .joined(separator: "/") + "/memory.pressure").flatMap(Self.pressure) else { return host }
        return Self.worse(host, own)
    }

    /// The level of a PSI file (`some avg10=… …` and `full avg10=… …`).
    static func pressure(_ text: String) -> MemoryPressureSignal? {
        func avg10(_ kind: String) -> Double? {
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: " ")
                guard fields.first.map(String.init) == kind else { continue }
                for field in fields.dropFirst() where field.hasPrefix("avg10=") {
                    return Double(field.dropFirst(6)).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                }
            }
            return nil
        }
        guard let some = avg10("some"), let full = avg10("full") else { return nil }
        if full >= criticalFullAvg10 { return .critical }
        if some >= warningSomeAvg10 { return .warning }
        return .normal
    }

    static func worse(_ lhs: MemoryPressureSignal, _ rhs: MemoryPressureSignal) -> MemoryPressureSignal {
        func rank(_ value: MemoryPressureSignal) -> Int {
            switch value {
            case .normal: 0
            case .warning: 1
            case .unavailable: 2
            case .critical: 3
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
    }

    // MARK: Disk

    static func filesystem(_ root: URL) throws -> (capacity: Int64, available: Int64, device: UInt64) {
        // POSIX statvfs (Glibc's module has no statfs): counts in f_frsize units.
        var filesystem = statvfs()
        guard statvfs(root.path, &filesystem) == 0 else {
            throw ResourceAdmissionError.invalidSample("statvfs failed: \(errno)")
        }
        let blockSize = Int64(filesystem.f_frsize)
        let (capacity, capacityOverflow) = Int64(filesystem.f_blocks).multipliedReportingOverflow(by: blockSize)
        let (available, availableOverflow) = Int64(filesystem.f_bavail).multipliedReportingOverflow(by: blockSize)
        var status = stat()
        guard !capacityOverflow, !availableOverflow, capacity > 0, available >= 0,
              stat(root.path, &status) == 0 else {
            throw ResourceAdmissionError.invalidSample("filesystem values unavailable")
        }
        return (capacity, available, UInt64(status.st_dev))
    }

    /// A small procfs or cgroupfs file, or `nil`.
    static func read(_ path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while bytes.count <= 1 << 16 {
            let count = buffer.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return String(decoding: bytes, as: UTF8.self) }
            bytes += buffer[0..<count]
        }
        return nil
    }
}
#endif
