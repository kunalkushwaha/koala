import Crypto
import Foundation
import KoalaSystem
import Testing
@testable import KoalaClient

// L08B: a server's first WebSocket frame can arrive in the same read as its
// 101 response. On Linux the manager's "attached" often did, the client lost
// it, and `koala cp` waited for it forever (W09A2B).

/// A raw Unix-socket server that accepts one upgrade and writes the 101 and
/// `frames` with one `write` (or one byte per write), then holds the
/// connection open. `accept` replaces the correct Sec-WebSocket-Accept.
private final class CoalescingUpgradeServer: @unchecked Sendable {
    let socket: URL
    private let listener: Int32

    init(directory: URL, frames: Data, accept forged: String? = nil, bytewise: Bool = false) throws {
        socket = directory.appendingPathComponent("api.sock")
        let descriptor = LibC.socket(AF_UNIX, LibC.streamSocket, 0)
        listener = descriptor
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socket.path.utf8)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
                for (index, byte) in bytes.enumerated() { target[index] = byte }
                target[bytes.count] = 0
            }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(bound == 0 && listen(descriptor, 8) == 0)
        Thread.detachNewThread {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            var request = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while !request.contains(Data("\r\n\r\n".utf8)) {
                let count = read(client, &chunk, chunk.count)
                guard count > 0 else { close(client); return }
                request.append(contentsOf: chunk.prefix(count))
            }
            let key = String(decoding: request, as: UTF8.self).split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                .map { $0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces) } ?? ""
            let accept = Data(Insecure.SHA1.hash(
                data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let reply = Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" +
                              "Connection: upgrade\r\nSec-WebSocket-Accept: \(forged ?? accept)\r\n\r\n").utf8) + frames
            if bytewise {
                for byte in reply { var value = byte; _ = write(client, &value, 1); usleep(200) }
            } else {
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            }
            Thread.sleep(forTimeInterval: 10)
            close(client)
        }
    }

    deinit { close(listener) }
}

/// An unmasked server text frame (payloads under 126 bytes).
private func textFrame(_ text: String) -> Data {
    let payload = Data(text.utf8)
    precondition(payload.count < 126)
    return Data([0x81, UInt8(payload.count)]) + payload
}

/// The first `count` messages, or what arrived before `seconds` passed.
private func firstMessages(_ stream: TransferStream, count: Int, seconds: Double) async -> [TransferStreamMessage] {
    let collected = TaskLocalBox()
    await withTaskGroup(of: Void.self) { group in
        group.addTask {
            for _ in 0..<count {
                // Ends on a close, an error or the deadline's cancellation.
                guard let message = try? await stream.receive(), message != .closed(code: nil),
                      !Task.isCancelled else { return }
                collected.append(message)
            }
        }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)) }
        await group.next()
        group.cancelAll()
    }
    return collected.values
}

private final class TaskLocalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TransferStreamMessage] = []
    func append(_ value: TransferStreamMessage) { lock.withLock { stored.append(value) } }
    var values: [TransferStreamMessage] { lock.withLock { stored } }
}

private func privateDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: "/tmp/kws-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return directory
}

@Test(.timeLimit(.minutes(1))) func framesInTheSameReadAsTheUpgradeResponseAreDelivered() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let attached = #"{"kind":"attached","acknowledgedBytes":0,"acknowledgedEntries":0}"#
    let progress = #"{"kind":"ack","bytes":0,"entries":0}"#
    let server = try CoalescingUpgradeServer(
        directory: directory, frames: textFrame(attached) + textFrame(progress))
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: server.socket))
    let stream = try await client.openTransferStream(transferID: "t-1", runID: "run-1")
    let messages = await firstMessages(stream, count: 2, seconds: 5)
    #expect(messages == [.text(Data(attached.utf8)), .text(Data(progress.utf8))],
            "both frames that followed the 101 in one write arrive, in order")
    await stream.close()
    withExtendedLifetime(server) {}
}

@Test(.timeLimit(.minutes(1))) func anUpgradeArrivingByteByByteStillDeliversItsFrames() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let attached = #"{"kind":"attached"}"#
    let server = try CoalescingUpgradeServer(directory: directory, frames: textFrame(attached), bytewise: true)
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: server.socket))
    let stream = try await client.openTransferStream(transferID: "t-1", runID: "run-1")
    #expect(await firstMessages(stream, count: 1, seconds: 5) == [.text(Data(attached.utf8))])
    await stream.close()
    withExtendedLifetime(server) {}
}

@Test(.timeLimit(.minutes(1))) func aForgedAcceptKeyIsNotAnUpgrade() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let server = try CoalescingUpgradeServer(
        directory: directory, frames: textFrame(#"{"kind":"attached"}"#),
        accept: "c29tZXRoaW5nIGVsc2U=")
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: server.socket))
    await #expect(throws: AttachError.transport("the upgrade response is not a WebSocket acceptance")) {
        _ = try await client.openTransferStream(transferID: "t-1", runID: "run-1")
    }
    withExtendedLifetime(server) {}
}
