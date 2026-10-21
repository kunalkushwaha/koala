import Foundation

/// L01C5: a host with no resource sampler yet (Linux until L06: /proc/meminfo,
/// cgroup v2, PSI). Every sample refuses, so admission admits nothing and
/// says why.
public struct UnavailableResourceSampler: HostResourceSampling {
    public static let reason = "host resource sampling is not available on this host yet"
    public init() {}
    public func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        throw ResourceAdmissionError.invalidSample(Self.reason)
    }
}
