#if os(Linux)
import CKoalaSystem
#endif
import Foundation
import KoalaSystem

/// S01C1: watches the host's routing environment and reports complete
/// snapshots. Any route-socket message (`PF_ROUTE` on macOS, rtnetlink on
/// Linux, L06E) triggers a full rescan within a 250 ms coalescing window
/// (never an incremental patch). Notification loss, socket
/// failure, a failed scan and system sleep/wake report `uncertain` before the
/// next rescan. The monitor holds no helper or packet descriptor.
///
/// C38 (#217): a missed wake signal can't leave sessions suspended for good.
/// After `wakeFallback` of awake time (a `SuspendingClock`, so time asleep
/// doesn't count) without `.woke`, the monitor rescans as if it had woken. A
/// route event whose delivery takes longer than `slowDelivery` is logged.
public actor HostRouteMonitor {
    enum Signal: Sendable { case changed, failed(String), sleeping, woke }

    private var revisions: HostRouteRevisions
    private let sink: @Sendable (HostRouteEvent) async -> Void
    private let window: Duration
    private let wakeFallback: Duration
    private let slowDelivery: Duration
    private let scan: @Sendable () throws -> HostRouteClassification
    /// C38: waits a duration of awake time (default: a `SuspendingClock`).
    private let awakeSleep: @Sendable (Duration) async throws -> Void
    private var log: @Sendable (String) -> Void
    /// C38: counts sleeps, so an earlier sleep's fallback can't end a later one.
    private var sleepGeneration: UInt64 = 0
    private var fallback: Task<Void, Never>?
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
        wakeFallback: Duration = .seconds(60), slowDelivery: Duration = .seconds(30),
        scan: @escaping @Sendable () throws -> HostRouteClassification = { try HostRouteScanner.classify() },
        awakeSleep: @escaping @Sendable (Duration) async throws -> Void = HostRouteMonitor.sleepAwake,
        log: @escaping @Sendable (String) -> Void = { _ in },
        sink: @escaping @Sendable (HostRouteEvent) async -> Void
    ) {
        revisions = HostRouteRevisions(initial: initial)
        self.sink = sink; self.window = window
        self.wakeFallback = wakeFallback; self.slowDelivery = slowDelivery
        self.scan = scan; self.awakeSleep = awakeSleep; self.log = log
        (signals, continuation) = AsyncStream.makeStream(of: Signal.self, bufferingPolicy: .bufferingNewest(64))
    }

    public var current: NetworkRouteSnapshot { revisions.current }

    /// Opens the route socket and power notifications, then processes them.
    /// `log` hears why power events are missing (Linux without a system bus).
    public func start(log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard processor == nil else { return }
        self.log = log
        reader = try RouteSocketReader(continuation: continuation)
        #if canImport(Darwin)
        power = PowerNotifications(continuation: continuation)
        #else
        power = PowerNotifications(continuation: continuation, log: log)
        #endif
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
        fallback?.cancel(); fallback = nil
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
            sleepGeneration += 1
            armFallback(for: sleepGeneration)
            await becomeUncertain("system sleep")
        case .woke:
            fallback?.cancel(); fallback = nil
            sleeping = false
            // C38: a wake after the fallback is still a wake. The fallback can
            // fire in an hours-long dark wake, and the full wake (the only one
            // macOS reports) can follow more sleep, so routes are re-proved.
            await becomeUncertain("system wake")
            scheduleRescan()
        }
    }

    /// C38: if no wake follows within `wakeFallback` of awake time, rescan.
    private func armFallback(for generation: UInt64) {
        fallback?.cancel()
        let delay = wakeFallback, awakeSleep = awakeSleep
        fallback = Task { [weak self] in
            do { try await awakeSleep(delay) } catch { return }
            await self?.wakeFallbackFired(generation)
        }
    }

    /// Awake time only: a `SuspendingClock` stops while the host is asleep.
    public static let sleepAwake: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0, clock: SuspendingClock())
    }

    func wakeFallbackFired(_ generation: UInt64) {
        guard sleeping, generation == sleepGeneration else { return }
        fallback = nil
        sleeping = false
        log("host routes: no wake signal after \(Self.seconds(wakeFallback)) s awake; rescanning")
        // Uncertain since the sleep: the next complete snapshot is a new
        // revision, and the sessions resume.
        uncertain = true
        scheduleRescan()
    }

    private func becomeUncertain(_ reason: String) async {
        uncertain = true
        await deliver(.uncertain(reason))
    }

    /// C38: delivers one event; one that takes longer than `slowDelivery` is
    /// logged once (the other way #217 could happen), and still awaited.
    private func deliver(_ event: HostRouteEvent) async {
        let threshold = slowDelivery, log = log, awakeSleep = awakeSleep
        let watch = Task {
            // Awake time only: a delivery that spans a sleep isn't slow.
            do { try await awakeSleep(threshold) } catch { return }
            log("host routes: a route event is still being applied after \(Self.seconds(threshold)) s")
        }
        await sink(event)
        watch.cancel()
    }

    private static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return attoseconds == 0 ? "\(seconds)" : String(format: "%.1f", Double(seconds) + Double(attoseconds) / 1e18)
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
        do { classification = try scan() } catch {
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
        await deliver(.snapshot(snapshot))
    }
}

/// A blocking reader of the route socket on its own thread: `PF_ROUTE` on
/// macOS, a `NETLINK_ROUTE` socket on IPv4 routes, addresses and links on
/// Linux (L06E).
final class RouteSocketReader: @unchecked Sendable {
    static func open() -> Int32 {
        #if canImport(Darwin)
        socket(PF_ROUTE, SOCK_RAW, 0)
        #else
        koala_route_monitor_open()
        #endif
    }

    private let lock = NSLock()
    private var fd: Int32
    private var stopped = false

    init(continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation) throws {
        fd = Self.open()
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
        fd = Self.open()
    }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
}

#if os(Linux)
/// L06E: logind's PrepareForSleep on the system bus, on its own thread: true
/// is `.sleeping`, false `.woke`. Only the bus name org.freedesktop.login1 is
/// heard, so another local user cannot fake a sleep. Like macOS, sleep is not
/// delayed: suspension is best effort before sleep and enforced on wake.
/// Without a system bus (a container) there are no power events, and the
/// monitor says so once.
final class PowerNotifications: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    init(continuation: AsyncStream<HostRouteMonitor.Signal>.Continuation, log: @escaping @Sendable (String) -> Void = { _ in }) {
        var reason = [CChar](repeating: 0, count: 256)
        guard let monitor = koala_sleep_monitor_open(&reason, reason.count) else {
            log("no sleep or wake events: \(String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))")
            return
        }
        let handle = UnsafeSendable(monitor)
        let thread = Thread { [self] in
            while !lock.withLock({ stopped }) {
                switch koala_sleep_monitor_next(handle.value, 500) {
                case 1: continuation.yield(.sleeping)
                case 0: continuation.yield(.woke)
                case 2: continue
                default:
                    continuation.yield(.failed("logind connection lost"))
                    lock.withLock { stopped = true }
                }
            }
            koala_sleep_monitor_close(handle.value)
        }
        thread.name = "koala-power"
        thread.start()
    }

    func stop() { lock.withLock { stopped = true } }
}

private struct UnsafeSendable: @unchecked Sendable {
    let value: UnsafeMutableRawPointer
    init(_ value: UnsafeMutableRawPointer) { self.value = value }
}
#endif
