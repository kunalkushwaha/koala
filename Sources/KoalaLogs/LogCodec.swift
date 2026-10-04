import Foundation
import KoalaCore

/// CRC-32C (Castagnoli), reflected polynomial 0x82F63B78.
public enum CRC32C {
    static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0x82F6_3B78 : value >> 1 }
        return value
    }

    public static func checksum<S: Sequence>(_ bytes: S, seed: UInt32 = 0) -> UInt32
        where S.Element == UInt8 {
        var crc = ~seed
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        return ~crc
    }
}

/// One segment record: `version u8, channel u8, sequence u64, length u32,
/// crc32c u32` (big-endian) then the payload. The CRC covers the first 14
/// header bytes and the payload.
public enum LogRecordCodec {
    public static let version: UInt8 = 1
    public static let headerBytes = 18
    public static let maximumPayloadBytes = 65_536

    public struct Record: Equatable, Sendable {
        public let channel: LogChannel
        public let sequence: Int64
        public let payload: Data
    }

    public static func encode(channel: LogChannel, sequence: Int64, payload: Data) -> Data {
        precondition(!payload.isEmpty && payload.count <= maximumPayloadBytes && sequence > 0)
        var header = Data([version, channel.code])
        append(UInt64(sequence), to: &header)
        append(UInt32(payload.count), to: &header)
        let crc = CRC32C.checksum(payload, seed: CRC32C.checksum(header))
        append(crc, to: &header)
        return header + payload
    }

    public enum DecodeOutcome: Equatable, Sendable {
        case record(Record, size: Int)
        /// Fewer bytes than a whole record remain.
        case incomplete
        case invalid(String)
    }

    /// Decodes the record at `offset` of `bytes` without trusting any field.
    public static func decode(_ bytes: Data, at offset: Int) -> DecodeOutcome {
        let start = bytes.startIndex + offset
        guard bytes.endIndex - start >= headerBytes else { return .incomplete }
        let header = bytes[start..<(start + headerBytes)]
        guard header[start] == version else { return .invalid("version") }
        guard let channel = LogChannel(code: header[start + 1]) else { return .invalid("channel") }
        let sequence = read(UInt64.self, header, start + 2)
        let length = Int(read(UInt32.self, header, start + 10))
        let stored = read(UInt32.self, header, start + 14)
        guard sequence > 0, sequence <= UInt64(Int64.max) else { return .invalid("sequence") }
        guard length > 0, length <= maximumPayloadBytes else { return .invalid("length") }
        guard bytes.endIndex - start - headerBytes >= length else { return .incomplete }
        let payload = bytes[(start + headerBytes)..<(start + headerBytes + length)]
        let crc = CRC32C.checksum(payload, seed: CRC32C.checksum(header.prefix(14)))
        guard crc == stored else { return .invalid("checksum") }
        return .record(Record(channel: channel, sequence: Int64(sequence), payload: Data(payload)),
                       size: headerBytes + length)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(_ type: T.Type, _ data: Data, _ at: Int) -> T {
        var value: T = 0
        for index in 0..<MemoryLayout<T>.size { value = value << 8 | T(data[at + index]) }
        return value
    }
}
