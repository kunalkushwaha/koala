import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

/// S01C1: watches the host's routing environment and reports complete
/// snapshots. Any route-socket message triggers a full rescan within a 250 ms
/// coalescing window (never an incremental patch). Notification loss, socket
/// failure, a failed scan and system sleep/wake report `uncertain` before the
/// next rescan. The monitor holds no helper or packet descriptor.
public actor HostRouteMonitor {
    enum Signal: Sendable { case changed, failed(String), sleeping, woke }

    private var revisions: HostRouteRevisions
    private let sink: @Sendable (HostRouteEvent) async -> Void
    private let window: Duration
    private let signals: AsyncStream<Signal>
    private let continuation: AsyncStream<Signal>.Continuation
    private var uncertain = false
    private var sleeping = false
    private var rescanScheduled = false
    private var processor: Task<Void, Never>?
    private var reader: RouteSocketReader?
    private var power: PowerNotifications?

    public init(
        initial: HostRouteClassification, window: Duration = .milliseconds(250),
        sink: @escaping @Sendable (HostRouteEvent) async -> Void
    ) {
        revisions = HostRouteRevisions(initial: initial)
        self.sink = sink; self.window = window
        (signals, continuation) = AsyncStream.makeStream(of: Signal.self, bufferingPolicy: .bufferingNewest(64))
    }

    public var current: NetworkRouteSnapshot { revisions.current }

    /// Opens the route socket and power notifications, then processes them.
    public func start() throws {
        guard processor == nil else { return }
        reader = try RouteSocketReader(continuation: continuation)
        power = PowerNotifications(continuation: continuation)
        let stream = signals
        processor = Task { [weak self] in
            for await signal in stream { await self?.handle(signal) }
        }
    }

    /// Treats the current view as uncertain and rescans (a failed initial
    /// scan): the next complete snapshot gets a newer revision.
    public func rescanNow() async {
        uncertain = true
        await rescan()
    }

    public func stop() {
        reader?.stop(); reader = nil
        power?.stop(); power = nil
        continuation.finish()
        processor?.cancel(); processor = nil
    }

    func handle(_ signal: Signal) async {
        switch signal {
        case .changed:
            scheduleRescan()
        case .failed(let reason):
            await becomeUncertain(reason)
            scheduleRescan()
        case .sleeping:
            sleeping = true
            await becomeUncertain("system sleep")
        case .woke:
            sleeping = false
            await becomeUncertain("system wake")
            scheduleRescan()
        }
    }

    private func becomeUncertain(_ reason: String) async {
        uncertain = true
        await sink(.uncertain(reason))
    }

    private func scheduleRescan() {
        guard !rescanScheduled else { return }
        rescanScheduled = true
        let window = window
        Task { [weak self] in
            try? await Task.sleep(for: window)
            await self?.rescan()
        }
    }

    func rescan() async {
        rescanScheduled = false
        guard !sleeping else { return }
        let classification: HostRouteClassification
        do { classification = try HostRouteScanner.classify() } catch {
            await becomeUncertain("route scan failed: \(error)")
            try? await Task.sleep(for: .seconds(1))
            scheduleRescan()
            return
        }
        await apply(classification)
    }

    /// Exposed for tests: applies one complete classification.
    func apply(_ classification: HostRouteClassification) async {
        let afterUncertainty = uncertain
        guard let snapshot = revisions.next(classification, afterUncertainty: afterUncertainty) else { return }
        uncertain = false
        await sink(.snapshot(snapshot))
    }
}

/// A blocking reader of the `PF_ROUTE` socket on its own thread.
final class RouteSocketReader: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var stopped = false

    init(continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation) throws {
        fd = socket(PF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else { throw NetworkProviderError.system("route socket", errno) }
        let thread = Thread { [self] in run(continuation) }
        thread.name = "koala-route-socket"
        thread.start()
    }

    private func run(_ continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation) {
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            lock.lock(); let current = fd; let done = stopped; lock.unlock()
            if done { break }
            var poller = pollfd(fd: current, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 500)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                continuation.yield(.failed("route socket poll: \(errno)")); reopen(); continue
            }
            let count = read(current, &buffer, buffer.count)
            if count > 0 {
                continuation.yield(.changed)
            } else if count < 0 && errno == ENOBUFS {
                // The kernel dropped notifications: the view may be stale.
                continuation.yield(.failed("route notification overflow"))
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                continuation.yield(.failed("route socket read: \(count < 0 ? errno : 0)")); reopen()
            }
        }
        lock.lock(); close(fd); fd = -1; lock.unlock()
    }

    private func reopen() {
        Thread.sleep(forTimeInterval: 1)
        lock.lock(); defer { lock.unlock() }
        close(fd)
        fd = socket(PF_ROUTE, SOCK_RAW, 0)
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
}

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
