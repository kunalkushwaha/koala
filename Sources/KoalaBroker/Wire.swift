import Foundation
import KoalaSystem

func now() -> Double { Date().timeIntervalSince1970 }

// MARK: - Descriptor passing

/// Sends bytes with at most one passed descriptor (SCM_RIGHTS).
public func sendWithDescriptor(_ socket: Int32, _ bytes: [UInt8], descriptor: Int32?) -> Bool {
    var payload = bytes
    return payload.withUnsafeMutableBytes { buffer -> Bool in
        var vector = iovec(iov_base: buffer.baseAddress, iov_len: buffer.count)
        var message = msghdr()
        message.msg_iov = withUnsafeMutablePointer(to: &vector) { $0 }
        message.msg_iovlen = 1
        let space = Int(cmsgSpace(MemoryLayout<Int32>.size))
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
        defer { control.deallocate() }
        if let descriptor {
            memset(control, 0, space)
            message.msg_control = control
            message.msg_controllen = .init(space)
            let header = control.assumingMemoryBound(to: cmsghdr.self)
            header.pointee.cmsg_len = .init(cmsgLength(MemoryLayout<Int32>.size))
            header.pointee.cmsg_level = SOL_SOCKET
            header.pointee.cmsg_type = Int32(SCM_RIGHTS)
            control.advanced(by: Int(cmsgLength(0))).storeBytes(of: descriptor, as: Int32.self)
        }
        return withUnsafePointer(to: &message) { sendmsg(socket, $0, sendNoSignalFlags) } == buffer.count
    }
}

/// Receives up to `capacity` bytes and any passed descriptors. Returns nil on
/// EOF or error, and ([], nil) for a truncated message. Extra descriptors
/// beyond the first are closed. Only the `msg_controllen` bytes the kernel
/// wrote are parsed: stale buffer contents must never be read as descriptors.
public func receiveWithDescriptor(_ socket: Int32, capacity: Int) -> (bytes: [UInt8], descriptor: Int32?)? {
    var buffer = [UInt8](repeating: 0, count: capacity)
    let space = Int(cmsgSpace(MemoryLayout<Int32>.size * 4))
    let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
    defer { control.deallocate() }
    memset(control, 0, space)
    var controlLength = 0
    var flags: Int32 = 0
    let count = buffer.withUnsafeMutableBytes { raw -> Int in
        var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
        var message = msghdr()
        message.msg_iov = withUnsafeMutablePointer(to: &vector) { $0 }
        message.msg_iovlen = 1
        message.msg_control = control
        message.msg_controllen = .init(space)
        let received = recvmsg(socket, &message, 0)
        controlLength = received >= 0 ? Int(message.msg_controllen) : 0
        flags = message.msg_flags
        return received
    }
    var descriptors: [Int32] = []
    var offset = 0
    while offset + Int(cmsgLength(0)) <= controlLength {
        let header = control.advanced(by: offset).assumingMemoryBound(to: cmsghdr.self)
        let length = Int(header.pointee.cmsg_len)
        guard length >= Int(cmsgLength(0)), offset + length <= controlLength else { break }
        if header.pointee.cmsg_level == SOL_SOCKET && header.pointee.cmsg_type == SCM_RIGHTS {
            let fdCount = (length - Int(cmsgLength(0))) / MemoryLayout<Int32>.size
            for index in 0..<fdCount {
                descriptors.append(control.advanced(by: offset + Int(cmsgLength(0)) + index * 4).load(as: Int32.self))
            }
        }
        offset += Int(cmsgSpace(length - Int(cmsgLength(0))))
    }
    let truncated = flags & Int32(MSG_TRUNC) != 0 || flags & Int32(MSG_CTRUNC) != 0
    if count <= 0 || truncated {
        descriptors.forEach { close($0) }
        return count > 0 ? ([], nil) : nil
    }
    for extra in descriptors.dropFirst() { close(extra) }
    if let first = descriptors.first { _ = fcntl(first, F_SETFD, FD_CLOEXEC) }
    return (Array(buffer[0..<count]), descriptors.first)
}

/// L01B3: `CMSG_ALIGN`, 4 on Darwin and `sizeof(size_t)` on Linux.
private func cmsgAlign(_ length: Int) -> Int {
    (length + controlMessageAlignment - 1) & ~(controlMessageAlignment - 1)
}
func cmsgLength(_ length: Int) -> Int { cmsgAlign(MemoryLayout<cmsghdr>.size) + length }
func cmsgSpace(_ length: Int) -> Int { cmsgAlign(MemoryLayout<cmsghdr>.size) + cmsgAlign(length) }

// MARK: - Stream I/O

func setTimeouts(_ fd: Int32, seconds: Double) {
    var value = timeval(tv_sec: .init(Int(seconds)), tv_usec: .init((seconds - Double(Int(seconds))) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif  // L01B3: Linux has no SO_NOSIGPIPE; its sends pass MSG_NOSIGNAL

}

func waitReadable(_ fd: Int32, until deadline: Double) -> Bool {
    while true {
        let remaining = deadline - now()
        if remaining <= 0 { return false }
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&entry, 1, Int32(min(remaining, 1) * 1000) + 1)
        if result > 0 { return true }
        if result < 0 && errno != EINTR { return true }
    }
}

public func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { writeNoSignal(fd, $0.baseAddress, $0.count) }
        if written <= 0 { return false }
        offset += written
    }
    return true
}

/// Reads exactly `count` bytes, or nil.
func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let got = bytes[offset...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if got <= 0 { return nil }
        offset += got
    }
    return bytes
}

public struct GuestRequest {
    public let method: String
    public let target: String
    public let headers: [(String, String)]
    public let body: [UInt8]

    public func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name }?.1 }
}

/// Reads one length-prefixed HTTP/1.1 request: headers at most 8 KiB and 32
/// lines, the body at most `maxBody`. Chunked bodies and `Expect` are refused.
func readGuestRequest(_ fd: Int32, deadline: Double, maxBody: Int) throws -> GuestRequest {
    var buffer: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 16384)
    var headerEnd: Int?
    while headerEnd == nil {
        guard waitReadable(fd, until: deadline) else { throw Refusal(408, "request_timeout") }
        let count = read(fd, &chunk, chunk.count)
        if count <= 0 { throw Refusal(400, "closed") }
        buffer += chunk[0..<count]
        headerEnd = findHeaderEnd(buffer)
        if headerEnd == nil && buffer.count > 8192 { throw Refusal(431, "headers_too_large") }
    }
    guard headerEnd! <= 8192, let text = String(bytes: buffer[0..<headerEnd!], encoding: .utf8) else {
        throw Refusal(431, "headers_too_large")
    }
    let lines = text.components(separatedBy: "\r\n")
    guard lines.count <= 33 else { throw Refusal(431, "headers_too_large") }
    let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
    guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { throw Refusal(400, "bad_request") }
    var headers: [(String, String)] = []
    var length: Int?
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
              !line[..<colon].contains(" "), !line.hasPrefix("\t") else { throw Refusal(400, "bad_request") }
        let name = line[..<colon].lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if name == "transfer-encoding" { throw Refusal(411, "length_required") }
        if name == "expect" { throw Refusal(400, "bad_request") }
        if name == "content-length" {
            guard length == nil, !value.isEmpty, value.count <= 10, value.allSatisfy(\.isASCII),
                  value.allSatisfy(\.isNumber), let parsed = Int(value) else { throw Refusal(400, "bad_request") }
            length = parsed
        }
        headers.append((name, value))
    }
    let method = String(requestLine[0])
    let bodyLength = length ?? 0
    if length == nil && ["POST", "PUT", "PATCH"].contains(method) { throw Refusal(411, "length_required") }
    guard bodyLength <= maxBody else { throw Refusal(413, "too_large") }
    var body = Array(buffer[(headerEnd! + 4)...])
    while body.count < bodyLength {
        guard waitReadable(fd, until: deadline) else { throw Refusal(408, "request_timeout") }
        let count = read(fd, &chunk, min(chunk.count, bodyLength - body.count + 1))
        if count <= 0 { throw Refusal(400, "closed") }
        body += chunk[0..<count]
    }
    guard body.count == bodyLength else { throw Refusal(400, "bad_request") }  // one request per connection
    return GuestRequest(method: method, target: String(requestLine[1]), headers: headers, body: body)
}

func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(bytes.count - 4) where bytes[index] == 13 && bytes[index + 1] == 10
        && bytes[index + 2] == 13 && bytes[index + 3] == 10 { return index }
    return nil
}

let reasons: [Int: String] = [
    200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 408: "Request Timeout",
    411: "Length Required", 413: "Content Too Large", 415: "Unsupported Media Type", 429: "Too Many Requests",
    431: "Request Header Fields Too Large", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
    504: "Gateway Timeout",
]

/// A complete error response with a fixed JSON body.
func errorResponse(_ status: Int, _ code: String) -> [UInt8] {
    let body = "{\"error\":{\"code\":\"\(code)\",\"source\":\"koala-broker\"}}"
    return Array(("HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\nContent-Type: application/json\r\n"
        + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body).utf8)
}

func chunk(_ bytes: [UInt8]) -> [UInt8] {
    bytes.isEmpty ? [] : Array((String(bytes.count, radix: 16) + "\r\n").utf8) + bytes + [13, 10]
}

let lastChunk = Array("0\r\n\r\n".utf8)
