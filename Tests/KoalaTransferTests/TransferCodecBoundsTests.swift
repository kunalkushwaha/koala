import Foundation
import Testing
@testable import KoalaTransferHost

// S02A2B2: an entry frame's path and link target are refused at decode when
// they pass the 4,096-byte path limit, as the encoder refuses them.
private func entryFrame(path: Int, target: Int) -> Data {
    var body = Data([1, 2]) + Data([0, 0, 0x01, 0xa4]) + Data(count: 8) + Data(count: 32)
    body += Data([UInt8(path >> 8), UInt8(path & 0xff)]) + Data(repeating: 0x61, count: path)
    body += Data([UInt8(target >> 8), UInt8(target & 0xff)]) + Data(repeating: 0x62, count: target)
    return body
}

@Test func entryFramesHoldThePathLimitAtDecode() throws {
    #expect(throws: Never.self) { _ = try TransferAgentCodec.decode(entryFrame(path: 4_096, target: 4_096)) }
    #expect(throws: TransferError.self) { _ = try TransferAgentCodec.decode(entryFrame(path: 4_097, target: 1)) }
    #expect(throws: TransferError.self) { _ = try TransferAgentCodec.decode(entryFrame(path: 1, target: 4_097)) }
}
