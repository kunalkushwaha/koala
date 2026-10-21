// Moved unchanged from HostRouteMonitor.swift (L06E): IOKit's system sleep
// and wake notifications for the route monitor. Linux's are in
// HostRouteMonitor.swift (logind).
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

/// System sleep/wake notifications. Sleep is acknowledged at once; the
/// sessions' suspension is best effort before sleep and enforced on wake.
final class PowerNotifications: @unchecked Sendable {
    static let canSystemSleep: UInt32 = 0xE000_0270
    static let systemWillSleep: UInt32 = 0xE000_0280
    static let systemHasPoweredOn: UInt32 = 0xE000_0300

    private let continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation
    private var rootPort: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private var runLoop: CFRunLoop?

    init(continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation) {
        self.continuation = continuation
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let callback: IOServiceInterestCallback = { refcon, _, messageType, argument in
                guard let refcon else { return }
                Unmanaged<PowerNotifications>.fromOpaque(refcon).takeUnretainedValue()
                    .handle(messageType, argument)
            }
            rootPort = IORegisterForSystemPower(
                Unmanaged.passUnretained(self).toOpaque(), &port, callback, &notifier)
            runLoop = CFRunLoopGetCurrent()
            if rootPort != 0, let port {
                CFRunLoopAddSource(runLoop, IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
                                   .defaultMode)
            }
            ready.signal()
            if rootPort != 0 { CFRunLoopRun() }
        }
        thread.name = "koala-power"
        thread.start()
        ready.wait()
    }

    private func handle(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
        switch message {
        case Self.canSystemSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        case Self.systemWillSleep:
            continuation.yield(.sleeping)
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        case Self.systemHasPoweredOn:
            continuation.yield(.woke)
        default:
            break
        }
    }

    func stop() {
        guard rootPort != 0 else { return }
        IODeregisterForSystemPower(&notifier)
        IOServiceClose(rootPort)
        if let port { IONotificationPortDestroy(port) }
        if let runLoop { CFRunLoopStop(runLoop) }
        rootPort = 0
    }
}
