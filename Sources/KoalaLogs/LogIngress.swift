import Foundation

/// The producers' side of the spool: a lock-protected byte queue that never
/// waits for the actor, the database or the disk. Bytes beyond the bound are
/// counted as dropped for their stream instead of queued.
public final class LogIngress: @unchecked Sendable {
    public enum Item: Equatable, Sendable {
        /// Output and the producer cursor it reaches (nil: no cursor).
        case bytes(Data, cursor: Int64?)
        /// Producer-side loss through `cursor`, ordered with the output.
        case sourceGap(through: Int64)
        /// The producer has seen everything through `cursor` and none of it
        /// belongs to this stream.
        case advance(to: Int64)
    }

    public struct Batch: Equatable, Sendable {
        public var items: [Item] = []
        public var droppedBytes: Int64 = 0
        /// The highest cursor among dropped offers.
        public var droppedCursor: Int64?

        public var queuedBytes: Int {
            items.reduce(0) { if case .bytes(let data, _) = $1 { $0 + data.count } else { $0 } }
        }
    }

    private let lock = NSLock()
    private let capacity: Int
    private var queued = 0
    private var order: [String] = []
    private var pending: [String: Batch] = [:]
    /// Streams with a refused offer since the last drain. Their later offers
    /// are refused too, so the loss is one contiguous run after the queued
    /// output: a smaller later chunk must not be queued past a dropped one.
    private var refused: Set<String> = []
    private var highWater = 0

    public init(capacityBytes: Int) {
        precondition(capacityBytes > 0)
        capacity = capacityBytes
    }

    /// Returns whether the bytes were queued (false: counted as dropped).
    @discardableResult
    public func offer(streamID: String, bytes: Data, sourceCursor: Int64? = nil) -> Bool {
        guard !bytes.isEmpty else { return true }
        return lock.withLock {
            if pending[streamID] == nil { order.append(streamID); pending[streamID] = Batch() }
            guard !refused.contains(streamID), queued + bytes.count <= capacity else {
                refused.insert(streamID)
                pending[streamID]!.droppedBytes += Int64(bytes.count)
                if let sourceCursor {
                    pending[streamID]!.droppedCursor = max(pending[streamID]!.droppedCursor ?? 0, sourceCursor)
                }
                return false
            }
            pending[streamID]!.items.append(.bytes(bytes, cursor: sourceCursor))
            queued += bytes.count
            highWater = max(highWater, queued)
            return true
        }
    }

    /// Queues producer-side loss in order with the stream's output. Gaps
    /// carry no bytes, so they are never refused.
    public func sourceGap(streamID: String, through cursor: Int64) {
        lock.withLock {
            if pending[streamID] == nil { order.append(streamID); pending[streamID] = Batch() }
            if case .sourceGap(let previous) = pending[streamID]!.items.last {
                pending[streamID]!.items[pending[streamID]!.items.count - 1] = .sourceGap(through: max(previous, cursor))
            } else {
                pending[streamID]!.items.append(.sourceGap(through: cursor))
            }
        }
    }

    /// Queues a cursor-only advance, in order with the stream's output.
    public func advance(streamID: String, to cursor: Int64) {
        lock.withLock {
            if pending[streamID] == nil { order.append(streamID); pending[streamID] = Batch() }
            // Byte-free items merge with an identical predecessor, so they
            // stay bounded by the (byte-bounded) output items between them.
            if case .advance(let previous) = pending[streamID]!.items.last {
                pending[streamID]!.items[pending[streamID]!.items.count - 1] = .advance(to: max(previous, cursor))
            } else {
                pending[streamID]!.items.append(.advance(to: cursor))
            }
        }
    }

    /// Takes everything queued, in first-offer order per stream.
    public func drain() -> [(streamID: String, batch: Batch)] {
        lock.withLock {
            let result = order.compactMap { id in pending[id].map { (id, $0) } }
            order = []; pending = [:]; refused = []; queued = 0
            return result
        }
    }

    public var queuedBytes: Int { lock.withLock { queued } }
    public var highWaterBytes: Int { lock.withLock { highWater } }
}
