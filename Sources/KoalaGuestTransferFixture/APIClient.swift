import Darwin
import Foundation

enum RawClientError: Error, CustomStringConvertible {
    case io(String)
    var description: String {
        switch self { case .io(let value): "raw client: \(value)" }
    }
}

/// Minimal HTTP/1.1 and RFC 6455 client over Koala's owner-only Unix socket.
enum RawSocket {
    static func connect(_ path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RawClientError.io("socket") }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < 104 else { close(descriptor); throw RawClientError.io("path") }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
                target.initialize(repeating: 0, count: 104)
                for (index, byte) in bytes.enumerated() { target[index] = byte }
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(descriptor); throw RawClientError.io("connect") }
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout.size(ofValue: timeout)))
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, 4)
        return descriptor
    }

    static func sendAll(_ bytes: [UInt8], _ descriptor: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            guard count > 0 else { throw RawClientError.io("write") }
            offset += count
        }
    }

    static func readUntil(_ marker: [UInt8], _ descriptor: Int32) throws -> [UInt8] {
        var result: [UInt8] = []; var byte: UInt8 = 0
        while result.count < 70_000 {
            guard Darwin.read(descriptor, &byte, 1) == 1 else { throw RawClientError.io("read") }
            result.append(byte)
            if result.suffix(marker.count).elementsEqual(marker) { return result }
        }
        throw RawClientError.io("header overflow")
    }

    static func readExactly(_ count: Int, _ descriptor: Int32) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count); var offset = 0
        while offset < count {
            let received = result.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!.advanced(by: offset), count - offset)
            }
            guard received > 0 else { throw RawClientError.io("read") }
            offset += received
        }
        return result
    }

    static func status(_ head: String) -> Int {
        Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
    }

    static func contentLength(_ head: String) -> Int {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return 0
    }
}

struct HTTPResult: Error {
    let status: Int
    let body: Data
    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }
    var errorCode: String? { (json["error"] as? [String: Any])?["code"] as? String }
}

func httpRequest(_ socket: URL, method: String, path: String, body: Data? = nil) throws -> HTTPResult {
    let descriptor = try RawSocket.connect(socket.path)
    defer { close(descriptor) }
    var lines = ["\(method) \(path) HTTP/1.1", "Host: koala", "Connection: close"]
    if let body {
        lines += ["Content-Type: application/json", "Content-Length: \(body.count)"]
    }
    let head = Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    try RawSocket.sendAll(head + [UInt8](body ?? Data()), descriptor)
    let response = String(decoding: try RawSocket.readUntil(Array("\r\n\r\n".utf8), descriptor),
                          as: UTF8.self)
    let length = RawSocket.contentLength(response)
    let data = length > 0 ? Data(try RawSocket.readExactly(length, descriptor)) : Data()
    return HTTPResult(status: RawSocket.status(response), body: data)
}

/// A WebSocket client; `open` returns the HTTP rejection when there is no upgrade.
final class RawWebSocket {
    let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    static func open(_ socket: URL, path: String) throws -> Result<RawWebSocket, HTTPResult> {
        let descriptor = try RawSocket.connect(socket.path)
        let request = [
            "GET \(path) HTTP/1.1", "Host: koala", "Upgrade: websocket", "Connection: Upgrade",
            "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
        ].joined(separator: "\r\n")
        try RawSocket.sendAll(Array(request.utf8), descriptor)
        let response = String(decoding: try RawSocket.readUntil(Array("\r\n\r\n".utf8), descriptor),
                              as: UTF8.self)
        let status = RawSocket.status(response)
        guard status == 101 else {
            let length = RawSocket.contentLength(response)
            let body = length > 0 ? Data((try? RawSocket.readExactly(length, descriptor)) ?? []) : Data()
            close(descriptor)
            return .failure(HTTPResult(status: status, body: body))
        }
        return .success(RawWebSocket(descriptor: descriptor))
    }

    deinit { close(descriptor) }

    func sendBinary(_ data: Data) throws {
        try RawSocket.sendAll(Self.maskedFrame(opcode: 2, payload: [UInt8](data)), descriptor)
    }

    func sendText(_ data: Data) throws {
        try RawSocket.sendAll(Self.maskedFrame(opcode: 1, payload: [UInt8](data)), descriptor)
    }

    /// The next frame: opcode 1 text, 2 binary, 8 close.
    func receive() throws -> (opcode: UInt8, payload: Data) {
        let head = try RawSocket.readExactly(2, descriptor)
        var length = UInt64(head[1] & 0x7f)
        if length == 126 {
            let bytes = try RawSocket.readExactly(2, descriptor)
            length = UInt64(bytes[0]) << 8 | UInt64(bytes[1])
        } else if length == 127 {
            let bytes = try RawSocket.readExactly(8, descriptor)
            length = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        guard head[1] & 0x80 == 0, length <= UInt64(1 << 20) else {
            throw RawClientError.io("server frame")
        }
        return (head[0] & 0x0f, Data(try RawSocket.readExactly(Int(length), descriptor)))
    }

    /// Reads text objects until one has a `kind` in `kinds`.
    func receiveText(until kinds: Set<String>) throws -> [[String: Any]] {
        var objects: [[String: Any]] = []
        while true {
            let frame = try receive()
            if frame.opcode == 8 { return objects }
            guard frame.opcode == 1,
                  let object = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
            else { continue }
            objects.append(object)
            if let kind = object["kind"] as? String, kinds.contains(kind) { return objects }
        }
    }

    private static func maskedFrame(opcode: UInt8, payload: [UInt8]) -> [UInt8] {
        let mask: [UInt8] = [7, 3, 5, 1]
        var frame: [UInt8] = [0x80 | opcode]
        if payload.count < 126 { frame.append(0x80 | UInt8(payload.count)) }
        else if payload.count <= Int(UInt16.max) {
            frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
        } else {
            frame += [0x80 | 127]
            frame += (0..<8).map { UInt8(truncatingIfNeeded: UInt64(payload.count) >> UInt64((7 - $0) * 8)) }
        }
        frame += mask
        frame += payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
        return frame
    }
}
