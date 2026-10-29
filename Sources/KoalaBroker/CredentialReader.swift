import Foundation

/// B01A2b2 (#218): a delete the keychain refuses because an earlier broker
/// owns the item (macOS); the manager deletes it instead.
public struct BrokerCredentialNotOwner: Error {
    public init() {}
}

/// B01A2b2 (#218): reads policies' credentials within a reload's deadline.
/// On macOS a read may wait on an approval prompt (after an upgrade, the item
/// trusts the earlier broker). The reload doesn't wait past its deadline: the
/// read goes on, and its result is kept for the next reload, which `onLate`
/// asks for. A credential whose read is still waiting isn't read again, so
/// one prompt is shown per item.
final class CredentialReader: @unchecked Sendable {
    typealias Read = @Sendable (String) -> Result<BrokerCredential, Error>

    private final class Pending: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var result: Result<BrokerCredential, Error>?
        var abandoned = false
    }

    private let read: Read
    private let lock = NSLock()
    private var running: Set<String> = []
    private var late: [String: Result<BrokerCredential, Error>] = [:]
    private var lateHandler: (@Sendable () -> Void)?

    init(read: @escaping Read) { self.read = read }

    /// Called (on the read's thread) when a read finishes after its reload
    /// stopped waiting.
    func onLate(_ handler: @escaping @Sendable () -> Void) { lock.withLock { lateHandler = handler } }

    func credential(_ name: String, deadline: DispatchTime) -> Result<BrokerCredential, Error> {
        let pending = Pending()
        let started: Result<BrokerCredential, Error>? = lock.withLock {
            if let result = late.removeValue(forKey: name) { return result }
            if running.contains(name) { return .failure(Self.pending(name)) }
            running.insert(name)
            return nil
        }
        if let started { return started }
        let read = self.read
        Thread.detachNewThread { [self] in
            let result = read(name)
            let handler: (@Sendable () -> Void)? = lock.withLock {
                running.remove(name)
                guard pending.abandoned else { pending.result = result; return nil }
                late[name] = result
                return lateHandler
            }
            pending.done.signal()
            handler?()
        }
        _ = pending.done.wait(timeout: deadline)
        return lock.withLock {
            if let result = pending.result { return result }
            pending.abandoned = true
            return .failure(Self.pending(name))
        }
    }

    static func pending(_ name: String) -> PolicyError {
        PolicyError("macOS is asking whether koala-broker may use credential \(name): choose Always Allow")
    }
}
