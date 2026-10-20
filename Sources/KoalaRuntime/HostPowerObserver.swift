import Foundation
import KoalaSystem

public enum HostPowerEventKind: String, Codable, Sendable {
    case willSleep = "will-sleep"
    case hasPoweredOn = "has-powered-on"
    /// The host slept and resumed. Detected from clock divergence, so it also
    /// covers dark wakes, which deliver no IOKit power notification to apps.
    case resumed
}

public struct HostPowerEvent: Codable, Equatable, Sendable {
    public let kind: HostPowerEventKind
    public let wallTime: Date
    /// Nanoseconds that stop while the host sleeps (`mach_absolute_time`;
    /// Linux `CLOCK_MONOTONIC`).
    public let absoluteNanoseconds: UInt64
    /// Nanoseconds that advance while the host sleeps (`mach_continuous_time`;
    /// Linux `CLOCK_BOOTTIME`).
    public let continuousNanoseconds: UInt64
    /// For `resumed`: time asleep since the previous divergence sample.
    public let sleptNanoseconds: UInt64?

    public init(
        kind: HostPowerEventKind, wallTime: Date,
        absoluteNanoseconds: UInt64, continuousNanoseconds: UInt64,
        sleptNanoseconds: UInt64? = nil
    ) {
        self.kind = kind; self.wallTime = wallTime
        self.absoluteNanoseconds = absoluteNanoseconds
        self.continuousNanoseconds = continuousNanoseconds
        self.sleptNanoseconds = sleptNanoseconds
    }

    public static func capture(
        _ kind: HostPowerEventKind, sleptNanoseconds: UInt64? = nil
    ) -> HostPowerEvent {
        HostPowerEvent(
            kind: kind, wallTime: Date(),
            absoluteNanoseconds: HostClocks.absoluteNanoseconds(),
            continuousNanoseconds: HostClocks.continuousNanoseconds(),
            sleptNanoseconds: sleptNanoseconds)
    }

    /// Continuous time minus absolute time: total host sleep since boot.
    public var sleepSinceBootNanoseconds: UInt64 {
        continuousNanoseconds &- absoluteNanoseconds
    }
}

/// Reports a resume when total host sleep grew between two samples.
public struct HostResumeDetector: Sendable {
    public let thresholdNanoseconds: UInt64
    private var lastSleep: UInt64?

    public init(thresholdNanoseconds: UInt64 = 1_000_000_000) {
        self.thresholdNanoseconds = thresholdNanoseconds
    }

    public mutating func sample(sleepSinceBoot: UInt64) -> UInt64? {
        defer { lastSleep = max(lastSleep ?? 0, sleepSinceBoot) }
        guard let lastSleep, sleepSinceBoot > lastSleep else { return nil }
        let slept = sleepSinceBoot - lastSleep
        return slept >= thresholdNanoseconds ? slept : nil
    }
}

public enum HostClocks {
    #if canImport(Darwin)
    public static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return ticks * UInt64(info.numer) / UInt64(info.denom)
    }
    #endif

    /// Time that stops while the host sleeps: `mach_absolute_time` on Darwin,
    /// `CLOCK_MONOTONIC` on Linux (L01C2).
    public static func absoluteNanoseconds() -> UInt64 {
        #if canImport(Darwin)
        nanoseconds(mach_absolute_time())
        #else
        clock(CLOCK_MONOTONIC)
        #endif
    }

    /// Time that keeps running while the host sleeps: `mach_continuous_time`
    /// on Darwin, `CLOCK_BOOTTIME` on Linux (L01C2).
    public static func continuousNanoseconds() -> UInt64 {
        #if canImport(Darwin)
        nanoseconds(mach_continuous_time())
        #else
        clock(CLOCK_BOOTTIME)
        #endif
    }

    #if !canImport(Darwin)
    private static func clock(_ id: clockid_t) -> UInt64 {
        var value = timespec()
        clock_gettime(id, &value)
        return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }
    #endif
}

/// IOKit messages are C macros that Swift does not import.
public enum HostPowerMessage: Equatable, Sendable {
    case canSystemSleep
    case systemWillSleep
    case systemHasPoweredOn
    case other

    public init(_ message: UInt32) {
        switch message {
        case 0xe000_0270: self = .canSystemSleep
        case 0xe000_0280: self = .systemWillSleep
        case 0xe000_0300: self = .systemHasPoweredOn
        default: self = .other
        }
    }

    /// Koala never vetoes or delays sleep, so every sleep query is acknowledged.
    public var requiresAcknowledgement: Bool {
        self == .canSystemSleep || self == .systemWillSleep
    }

    public var event: HostPowerEventKind? {
        switch self {
        case .systemWillSleep: .willSleep
        case .systemHasPoweredOn: .hasPoweredOn
        case .canSystemSleep, .other: nil
        }
    }
}

