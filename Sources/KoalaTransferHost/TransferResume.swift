import Foundation

/// W09A2B: replays a freshly walked source from a receiver's acknowledged
/// position (`attached`'s `acknowledgedEntries`/`acknowledgedBytes`), as
/// W04B2B proved: entries already acknowledged are skipped, content before
/// the acknowledged byte is dropped, and a frame that straddles it is
/// trimmed. The manifest is always sent.
public struct TransferResumeFilter: Sendable {
    private let skipEntries: Int64
    private let skipBytes: Int64
    private var entries: Int64 = 0

    public init(acknowledgedEntries: Int64, acknowledgedBytes: Int64) {
        skipEntries = max(0, acknowledgedEntries); skipBytes = max(0, acknowledgedBytes)
    }

    /// The frame to send for `frame`, or nil when the receiver has it.
    public mutating func next(_ frame: TransferFrame) -> TransferFrame? {
        switch frame {
        case .entry:
            entries += 1
            return entries <= skipEntries ? nil : frame
        case .content(let offset, let entryOffset, let bytes):
            let end = offset + Int64(bytes.count)
            if end <= skipBytes { return nil }
            guard offset < skipBytes else { return frame }
            let skip = Int(skipBytes - offset)
            return .content(transferOffset: skipBytes, entryOffset: entryOffset + Int64(skip),
                            bytes: Data(bytes.dropFirst(skip)))
        default:
            return frame
        }
    }
}
