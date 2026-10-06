import Foundation

/// Runs a blocking call on its own thread and waits for it at most
/// `seconds` (W06D). Used for login-keychain calls, which block while macOS
/// shows an approval prompt (for example after an upgrade changed the
/// manager's signature). On timeout it returns nil; the call keeps running
/// and its late result is discarded. A dedicated thread, not a dispatch
/// pool, so blocked calls never starve other work (C02A).
public enum BoundedCall {
    public static func run<T>(seconds: Double, _ body: @escaping () -> T) -> T? {
        let box = Box<T>(body)
        Thread.detachNewThread { box.execute() }
        guard box.done.wait(timeout: .now() + seconds) == .success else { return nil }
        return box.value
    }

    private final class Box<T>: @unchecked Sendable {
        let body: () -> T
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: T?
        init(_ body: @escaping () -> T) { self.body = body }
        func execute() {
            let value = body()
            lock.withLock { result = value }
            done.signal()
        }
        var value: T? { lock.withLock { result } }
    }
}
