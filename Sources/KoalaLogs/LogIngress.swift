import Foundation

/// The producers' side of the spool: a lock-protected byte queue that never
/// waits for the actor, the database or the disk. Bytes beyond the bound are
/// counted as dropped for their stream instead of queued.
public final class LogIngress: @unchecked Sendable {
    public struct Batch: Equatable, Sendable {
        public var chunks: [Data] = []
        public var droppedBytes: Int64 = 0
    }

    private let lock = NSLock()
    private let capacity: Int
    private var queued = 0
    private var order: [String] = []
    private var pending: [String: Batch] = [:]
    private(set) var highWater = 0

    public init(capacityBytes: Int) {
        precondition(capacityBytes > 0)
        capacity = capacityBytes
    }

    /// Returns whether the bytes were queued (false: counted as dropped).
    @discardableResult
    public func offer(streamID: String, bytes: Data) -> Bool {
        guard !bytes.isEmpty else { return true }
        return lock.withLock {
            if pending[streamID] == nil { order.append(streamID); pending[streamID] = Batch() }
            guard queued + bytes.count <= capacity else {
                pending[streamID]!.droppedBytes += Int64(bytes.count)
                return false
            }
            pending[streamID]!.chunks.append(bytes)
            queued += bytes.count
            highWater = max(highWater, queued)
            return true
        }
    }

    /// Takes everything queued, in first-offer order per stream.
    public func drain() -> [(streamID: String, batch: Batch)] {
        lock.withLock {
            let result = order.compactMap { id in pending[id].map { (id, $0) } }
            order = []; pending = [:]; queued = 0
            return result
        }
    }

    public var queuedBytes: Int { lock.withLock { queued } }
    public var highWaterBytes: Int { lock.withLock { highWater } }
}
