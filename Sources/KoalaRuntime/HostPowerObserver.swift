import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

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
    /// `mach_absolute_time` in nanoseconds; stops while the host sleeps.
    public let absoluteNanoseconds: UInt64
    /// `mach_continuous_time` in nanoseconds; advances while the host sleeps.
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
            absoluteNanoseconds: HostClocks.nanoseconds(mach_absolute_time()),
            continuousNanoseconds: HostClocks.nanoseconds(mach_continuous_time()),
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
    public static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return ticks * UInt64(info.numer) / UInt64(info.denom)
    }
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

public enum HostPowerObserverError: Error, Equatable {
    case registrationFailed
}

public final class HostPowerObserver: @unchecked Sendable {
    public typealias Handler = @Sendable (HostPowerEvent) -> Void

    private let handler: Handler
    private let resumePollInterval: DispatchTimeInterval
    private let queue = DispatchQueue(label: "dev.koala.host-power")
    private let lock = NSLock()
    private var rootPort: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var resumeTimer: DispatchSourceTimer?
    private var resumeDetector = HostResumeDetector()

    public init(
        resumePollInterval: DispatchTimeInterval = .seconds(5),
        handler: @escaping Handler
    ) {
        self.resumePollInterval = resumePollInterval
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        try lock.withLock {
            guard rootPort == 0 else { return }
            var port: IONotificationPortRef?
            var object: io_object_t = 0
            let root = IORegisterForSystemPower(
                Unmanaged.passUnretained(self).toOpaque(), &port,
                { refcon, _, message, argument in
                    guard let refcon else { return }
                    Unmanaged<HostPowerObserver>.fromOpaque(refcon)
                        .takeUnretainedValue()
                        .receive(message: message, argument: argument)
                }, &object)
            guard root != 0, let port else {
                throw HostPowerObserverError.registrationFailed
            }
            IONotificationPortSetDispatchQueue(port, queue)
            rootPort = root; notificationPort = port; notifier = object
            resumeDetector = HostResumeDetector()
            _ = resumeDetector.sample(
                sleepSinceBoot: HostPowerEvent.capture(.resumed).sleepSinceBootNanoseconds)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + resumePollInterval, repeating: resumePollInterval,
                leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.sampleResume() }
            timer.resume()
            resumeTimer = timer
        }
    }

    public func stop() {
        lock.withLock {
            guard rootPort != 0 else { return }
            resumeTimer?.cancel(); resumeTimer = nil
            if notifier != 0 { IODeregisterForSystemPower(&notifier) }
            if let notificationPort { IONotificationPortDestroy(notificationPort) }
            IOServiceClose(rootPort)
            rootPort = 0; notificationPort = nil; notifier = 0
        }
    }

    private func sampleResume() {
        let now = HostPowerEvent.capture(.resumed)
        let slept = lock.withLock {
            resumeDetector.sample(sleepSinceBoot: now.sleepSinceBootNanoseconds)
        }
        if let slept {
            handler(HostPowerEvent(
                kind: .resumed, wallTime: now.wallTime,
                absoluteNanoseconds: now.absoluteNanoseconds,
                continuousNanoseconds: now.continuousNanoseconds,
                sleptNanoseconds: slept))
        }
    }

    private func receive(message: natural_t, argument: UnsafeMutableRawPointer?) {
        let classified = HostPowerMessage(message)
        let event = classified.event.map { HostPowerEvent.capture($0) }
        if classified.requiresAcknowledgement {
            let root = lock.withLock { rootPort }
            if root != 0 {
                IOAllowPowerChange(root, Int(bitPattern: argument))
            }
        }
        if let event { handler(event) }
    }
}
