// Moved unchanged from HostPowerObserver.swift (L01C2): the IOKit observer is
// macOS-only and excluded on Linux (logind PrepareForSleep: L06).
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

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
