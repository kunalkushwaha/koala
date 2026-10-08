import Darwin
import Foundation
import KoalaAPI
import KoalaWorker
import Testing
@testable import KoalaManager

// S02A2B2: the manager bounds what a worker stream sends back for one
// command, and the frame decoder holds the encoder's payload limits.

private func attachResponse() throws -> WorkerStreamAttachResponse {
    try JSONDecoder().decode(WorkerStreamAttachResponse.self, from: Data("""
        {"schemaVersion":1,"type":"stream-attached","runId":"r","workerInstanceId":"w","subscriberId":"s",\
        "executionId":"e","mode":"pipes","writer":false,"nonce":"n","proof":"p","protocol":{"major":1,"minor":2}}
        """.utf8))
}

/// A session on one end of a socket pair, and a worker on the other that
/// answers the first command with `frames` and never acknowledges it.
private func floodedPoll(_ frames: [Data]) async throws -> String {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    var on: Int32 = 1
    _ = setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let worker = pair[1]
    let session = UnixWorkerStreamSession(descriptor: pair[0], response: try attachResponse())
    let thread = Thread {
        _ = try? WorkerControlServer.readFrame(worker)
        for frame in frames { if (try? WorkerControlServer.writeFrame(frame, to: worker)) == nil { break } }
        Darwin.close(worker)
    }
    thread.start()
    do { _ = try await session.poll(); return "no error" } catch { return "\(error)" }
}

private func output(_ sequence: UInt64, _ bytes: Int) throws -> Data {
    try WorkerStreamFrameCodec.encodeServer(.output(.init(
        sequence: sequence, channel: .stdout, bytes: Data(repeating: 0x41, count: bytes))))
}

@Test func aWorkerCannotFloodOneCommandWithFrames() async throws {
    let frames = try (1...3_000).map { try output(UInt64($0), 1) }
    let message = try await floodedPoll(frames)
    #expect(message.contains("frames"), "\(message)")
}

@Test func aWorkerCannotFloodOneCommandWithBytes() async throws {
    let frames = try (1...200).map { try output(UInt64($0), 64 << 10) }  // 12.5 MiB
    let message = try await floodedPoll(frames)
    #expect(message.contains("bytes"), "\(message)")
}

@Test func streamFrameDecoderHoldsTheEncodersLimits() throws {
    let largest = try output(1, 64 << 10)
    #expect(throws: Never.self) { _ = try WorkerStreamFrameCodec.decodeServer(largest) }
    #expect(throws: (any Error).self) { _ = try WorkerStreamFrameCodec.decodeServer(largest + Data([0x41])) }
}
