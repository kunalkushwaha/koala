import Foundation

/// Translates W04A1 frames to and from the guest agent's binary framing
/// (docs/tasks/W04A2A.md). Bodies exclude the agent's length prefix.
public enum TransferAgentCodec {
    static let kinds: [TransferEntryType: UInt8] = [.directory: 0, .regular: 1, .symlink: 2]

    public static func encode(_ frame: TransferFrame) throws -> Data {
        switch frame {
        case .entry(let entry):
            guard let kind = kinds[entry.type], (0...0o777).contains(entry.mode) else {
                throw TransferError.invalidEntry(entry.path)
            }
            let path = Data(entry.path.utf8), target = Data((entry.target ?? "").utf8)
            guard path.count <= 4096, target.count <= 4096 else {
                throw TransferError.invalidPath(entry.path)
            }
            var body = Data([1, kind]) + be32(UInt32(entry.mode)) + be64(UInt64(entry.size ?? 0))
            body += try entry.sha256.map(rawDigest) ?? Data(count: 32)
            body += be16(UInt16(path.count)) + path + be16(UInt16(target.count)) + target
            return body
        case .content(let transferOffset, let entryOffset, let bytes):
            guard (1...TransferFrame.maximumContentBytes).contains(bytes.count),
                  transferOffset >= 0, entryOffset >= 0 else {
                throw TransferError.invalidFrame("content")
            }
            return Data([2]) + be64(UInt64(transferOffset)) + be64(UInt64(entryOffset)) + bytes
        case .manifest(let digest, let entries, let bytes):
            return Data([3]) + (try rawDigest(digest)) + be64(UInt64(entries)) + be64(UInt64(bytes))
        case .query:
            return Data([4])
        case .error:
            return Data([5]) // the host's only error is a cancel
        case .ack(let bytes, let entries):
            return Data([0x81]) + be64(UInt64(bytes)) + be64(UInt64(entries))
        case .manifestAck(let digest):
            return Data([0x82]) + (try rawDigest(digest))
        }
    }

    public static func decode(_ body: Data) throws -> TransferFrame {
        let bytes = [UInt8](body)
        guard let type = bytes.first else { throw TransferError.invalidFrame("empty") }
        let rest = Array(bytes.dropFirst())
        switch type {
        case 1:
            guard rest.count >= 49 else { throw TransferError.invalidFrame("entry") }
            let kind = rest[0]
            let mode = Int(u32(rest, 1)), size = u64(rest, 5)
            let digest = Data(rest[13..<45])
            // S02A2B2: the encoder's 4,096-byte limits hold on decode too.
            let pathLength = Int(u16(rest, 45))
            guard pathLength <= 4096, rest.count >= 49 + pathLength else { throw TransferError.invalidFrame("entry") }
            let targetLength = Int(u16(rest, 47 + pathLength))
            guard targetLength <= 4096, rest.count == 49 + pathLength + targetLength,
                  let path = String(bytes: rest[47..<47 + pathLength], encoding: .utf8),
                  let target = String(bytes: rest[(49 + pathLength)...], encoding: .utf8),
                  size <= UInt64(Int64.max) else {
                throw TransferError.invalidFrame("entry")
            }
            let zero = digest.allSatisfy { $0 == 0 }
            switch kind {
            case 0:
                guard size == 0, zero, target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .directory, mode: mode))
            case 1:
                guard target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .regular, mode: mode,
                                            size: Int64(size), sha256: hexDigest(digest)))
            case 2:
                guard size == 0, zero, !target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .symlink, mode: mode, target: target))
            default:
                throw TransferError.invalidFrame("entry kind")
            }
        case 2:
            guard rest.count > 16, rest.count - 16 <= TransferFrame.maximumContentBytes,
                  u64(rest, 0) <= UInt64(Int64.max), u64(rest, 8) <= UInt64(Int64.max) else {
                throw TransferError.invalidFrame("content")
            }
            return .content(transferOffset: Int64(u64(rest, 0)), entryOffset: Int64(u64(rest, 8)),
                            bytes: Data(rest[16...]))
        case 3:
            guard rest.count == 48 else { throw TransferError.invalidFrame("manifest") }
            return .manifest(digest: hexDigest(Data(rest[0..<32])),
                             entries: Int64(clamping: u64(rest, 32)),
                             bytes: Int64(clamping: u64(rest, 40)))
        case 0x81:
            guard rest.count == 16 else { throw TransferError.invalidFrame("ack") }
            return .ack(bytes: Int64(clamping: u64(rest, 0)), entries: Int64(clamping: u64(rest, 8)))
        case 0x82:
            guard rest.count == 32 else { throw TransferError.invalidFrame("manifest ack") }
            return .manifestAck(digest: hexDigest(Data(rest)))
        case 0x83:
            guard (1...64).contains(rest.count),
                  rest.allSatisfy({ (65...90).contains($0) || $0 == 95 }) else {
                throw TransferError.invalidFrame("error")
            }
            return .error(code: String(decoding: rest, as: UTF8.self))
        default:
            throw TransferError.invalidFrame("type \(type)")
        }
    }

    static func rawDigest(_ value: String) throws -> Data {
        guard value.hasPrefix("sha256:"), value.utf8.count == 71 else {
            throw TransferError.invalidFrame("digest")
        }
        var data = Data()
        var index = value.index(value.startIndex, offsetBy: 7)
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16),
                  value[index..<next].allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw TransferError.invalidFrame("digest")
            }
            data.append(byte); index = next
        }
        return data
    }

    static func hexDigest(_ data: Data) -> String {
        "sha256:" + data.map { String(format: "%02x", $0) }.joined()
    }

    private static func be16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xff)]) }
    private static func be32(_ v: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) }) }
    private static func be64(_ v: UInt64) -> Data { Data((0..<8).map { UInt8(truncatingIfNeeded: v >> (56 - 8 * $0)) }) }
    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(b[i + $1]) }
    }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 << 8 | UInt64(b[i + $1]) }
    }
}
