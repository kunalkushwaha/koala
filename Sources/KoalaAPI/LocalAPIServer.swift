import Darwin
import Foundation

public final class LocalAPIServer: @unchecked Sendable {
    public static let maximumHeaderBytes = 64 * 1024
    public static let maximumControlBodyBytes = 1024 * 1024

    public let socketURL: URL
    public let expectedUID: uid_t
    public let maximumActiveConnections: Int

    private let router: APIRouter
    private let stateLock = NSLock()
    private let acceptQueue = DispatchQueue(label: "dev.koala.local-api.accept")
    private var listener: Int32 = -1
    private var running = false
    private var starting = false
    private var activeConnections = 0
    private var socketIdentity: (device: dev_t, inode: ino_t)?

    public init(
        socketURL: URL, expectedUID: uid_t = geteuid(), maximumActiveConnections: Int = 32,
        router: APIRouter
    ) {
        self.socketURL = socketURL
        self.expectedUID = expectedUID
        self.maximumActiveConnections = maximumActiveConnections
        self.router = router
    }

    public func start() throws {
        stateLock.lock()
        guard !running, !starting else {
            stateLock.unlock()
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL", message: "Server already running.",
                retryable: false)
        }
        starting = true
        stateLock.unlock()
        var didStart = false
        defer {
            if !didStart {
                stateLock.lock()
                starting = false
                stateLock.unlock()
            }
        }
        guard maximumActiveConnections > 0 else {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL", message: "Invalid connection budget.",
                retryable: false)
        }
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try requireOwnedDirectory(directory)
        guard chmod(directory.path, 0o700) == 0 else { throw posix("chmod runtime directory") }
        try removeOwnedStaleSocket()

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posix("create unix socket") }
        do {
            var noSignal: Int32 = 1
            guard setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else {
                throw posix("configure unix socket")
            }
            var address = try unixAddress(path: socketURL.path)
            let addressLength = socklen_t(MemoryLayout<sockaddr_un>.size)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, addressLength)
                }
            }
            guard bound == 0 else { throw posix("bind unix socket") }
            guard chmod(socketURL.path, 0o600) == 0 else { throw posix("chmod unix socket") }
            guard listen(descriptor, Int32(maximumActiveConnections)) == 0 else {
                throw posix("listen unix socket")
            }
        } catch {
            close(descriptor)
            unlink(socketURL.path)
            throw error
        }
        var information = stat()
        guard lstat(socketURL.path, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFSOCK else {
            close(descriptor)
            unlink(socketURL.path)
            throw posix("inspect bound unix socket")
        }
        let identity = (device: information.st_dev, inode: information.st_ino)
        stateLock.lock()
        listener = descriptor
        running = true
        starting = false
        socketIdentity = identity
        stateLock.unlock()
        didStart = true
        acceptQueue.async { [weak self] in self?.acceptLoop() }
    }

    public func stop() {
        stateLock.lock()
        let descriptor = listener
        let identity = socketIdentity
        listener = -1
        running = false
        socketIdentity = nil
        stateLock.unlock()
        if descriptor >= 0 {
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
        }
        if descriptor >= 0, let identity { unlinkSocket(matching: identity) }
    }

    deinit { stop() }

    private func acceptLoop() {
        while true {
            stateLock.lock()
            let shouldRun = running
            let descriptor = listener
            stateLock.unlock()
            guard shouldRun, descriptor >= 0 else { return }
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let polled = poll(&pollDescriptor, 1, 100)
            if polled < 0 {
                if errno == EINTR { continue }
                return
            }
            guard polled > 0, pollDescriptor.revents & Int16(POLLIN) != 0 else { continue }
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else {
                if errno == EINTR { continue }
                continue
            }
            configureTimeouts(connection)
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(connection, &peerUID, &peerGID) == 0,
                  peerUID == expectedUID else {
                let response = APIResponse.failure(
                    status: 403, code: "UNAUTHORIZED_PEER",
                    message: "The local peer is not authorized.", retryable: false,
                    requestID: UUID().uuidString.lowercased())
                write(response, to: connection)
                close(connection)
                continue
            }
            guard admitConnection() else {
                let response = APIResponse.failure(
                    status: 429, code: "RESOURCE_EXHAUSTED",
                    message: "The local API connection budget is exhausted.", retryable: true,
                    requestID: UUID().uuidString.lowercased())
                write(response, to: connection)
                close(connection)
                continue
            }
            Task.detached { [weak self] in
                guard let self else { close(connection); return }
                defer {
                    close(connection)
                    self.releaseConnection()
                }
                do {
                    let request = try self.readRequest(from: connection, peerUID: peerUID)
                    let response = await self.router.route(request)
                    self.write(response, to: connection)
                } catch let failure as APIProtocolFailure {
                    self.write(.failure(
                        status: failure.status, code: failure.code, message: failure.message,
                        retryable: failure.retryable,
                        requestID: UUID().uuidString.lowercased()), to: connection)
                } catch {
                    self.write(.failure(
                        status: 500, code: "INTERNAL",
                        message: "The request could not be completed.", retryable: false,
                        requestID: UUID().uuidString.lowercased()), to: connection)
                }
            }
        }
    }

    private func admitConnection() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeConnections < maximumActiveConnections else { return false }
        activeConnections += 1
        return true
    }

    private func releaseConnection() {
        stateLock.lock()
        activeConnections = max(0, activeConnections - 1)
        stateLock.unlock()
    }

    private func readRequest(from descriptor: Int32, peerUID: uid_t) throws -> APIRequest {
        var data = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headerRange: Range<Data.Index>?
        while headerRange == nil {
            guard data.count <= Self.maximumHeaderBytes else { throw headerTooLarge() }
            data.append(try receive(descriptor, maximum: 16 * 1024))
            headerRange = data.range(of: separator)
        }
        guard let headerRange else { throw malformed() }
        guard headerRange.lowerBound <= Self.maximumHeaderBytes else { throw headerTooLarge() }
        let headerData = data[..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { throw malformed() }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { throw malformed() }
        let requestLine = first.split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { throw malformed() }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        guard ["GET", "POST", "PUT", "DELETE"].contains(method),
              target.first == "/", !target.contains("#") else { throw malformed() }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw malformed() }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard validHeaderName(name), validHeaderValue(value), headers[name] == nil else {
                throw malformed()
            }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil else {
            throw APIProtocolFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "Transfer-Encoding is not supported.", retryable: false)
        }
        if let encoding = headers["content-encoding"], encoding.lowercased() != "identity" {
            throw APIProtocolFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "Content compression is not supported.", retryable: false)
        }
        let contentLength: Int
        if let raw = headers["content-length"] {
            guard let parsed = Int(raw), parsed >= 0 else { throw malformed() }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        guard contentLength <= Self.maximumControlBodyBytes else {
            throw APIProtocolFailure(
                status: 413, code: "PAYLOAD_TOO_LARGE",
                message: "The control request body exceeds 1 MiB.", retryable: false)
        }
        let bodyStart = headerRange.upperBound
        var body = Data(data[bodyStart...])
        guard body.count <= contentLength else {
            throw APIProtocolFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "HTTP request pipelining is not supported.", retryable: false)
        }
        while body.count < contentLength {
            body.append(try receive(descriptor, maximum: min(16 * 1024, contentLength - body.count)))
        }
        guard let components = URLComponents(string: "http://koala.invalid\(target)"),
              let path = components.url?.path else { throw malformed() }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard query[item.name] == nil else { throw malformed() }
            query[item.name] = item.value ?? ""
        }
        return APIRequest(
            method: method, path: path, query: query, headers: headers, body: body,
            peerUID: UInt32(peerUID))
    }

    private func receive(_ descriptor: Int32, maximum: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maximum)
        while true {
            let count = Darwin.recv(descriptor, &buffer, maximum, 0)
            if count > 0 { return Data(buffer.prefix(count)) }
            if count == 0 {
                throw APIProtocolFailure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The HTTP request ended unexpectedly.", retryable: false)
            }
            if errno == EINTR { continue }
            throw posix("read unix socket")
        }
    }

    private func write(_ response: APIResponse, to descriptor: Int32) {
        let reason: String
        switch response.status {
        case 200: reason = "OK"
        case 201: reason = "Created"
        case 202: reason = "Accepted"
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 412: reason = "Precondition Failed"
        case 413: reason = "Payload Too Large"
        case 429: reason = "Too Many Requests"
        default: reason = "Internal Server Error"
        }
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        for (name, value) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            guard !name.contains("\r"), !name.contains("\n"),
                  !value.contains("\r"), !value.contains("\n") else { continue }
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        sendAll(Data(head.utf8) + response.body, to: descriptor)
    }

    private func sendAll(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(descriptor, base.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if count == 0 { return }
                offset += count
            }
        }
    }

    private func configureTimeouts(_ descriptor: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
            socklen_t(MemoryLayout.size(ofValue: timeout)))
        var noSignal: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
            socklen_t(MemoryLayout.size(ofValue: noSignal)))
    }

    private func removeOwnedStaleSocket() throws {
        var information = stat()
        if lstat(socketURL.path, &information) != 0 {
            if errno == ENOENT { return }
            throw posix("inspect unix socket")
        }
        guard (information.st_mode & S_IFMT) == S_IFSOCK,
              information.st_uid == geteuid() else {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL",
                message: "The configured socket path is not an owned socket.", retryable: false)
        }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw posix("probe unix socket") }
        defer { close(probe) }
        var address = try unixAddress(path: socketURL.path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL",
                message: "The configured Unix socket is already active.", retryable: false)
        }
        let connectError = errno
        guard connectError == ECONNREFUSED || connectError == ENOENT else {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL",
                message: "The configured Unix socket cannot be safely replaced.", retryable: false)
        }
        if connectError == ENOENT { return }
        unlinkSocket(matching: (information.st_dev, information.st_ino))
    }

    private func unlinkSocket(matching identity: (device: dev_t, inode: ino_t)) {
        var information = stat()
        guard lstat(socketURL.path, &information) == 0,
              information.st_dev == identity.device,
              information.st_ino == identity.inode,
              (information.st_mode & S_IFMT) == S_IFSOCK else { return }
        _ = unlink(socketURL.path)
    }

    private func requireOwnedDirectory(_ url: URL) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFDIR,
              information.st_uid == geteuid() else {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL",
                message: "The runtime path must be an owned directory.", retryable: false)
        }
    }

    private func unixAddress(path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard bytes.count <= capacity else {
            throw APIProtocolFailure(
                status: 500, code: "INTERNAL",
                message: "The Unix socket path is too long.", retryable: false)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: capacity) { target in
                for (offset, byte) in bytes.enumerated() { target[offset] = byte }
            }
        }
        return address
    }

    private func malformed() -> APIProtocolFailure {
        APIProtocolFailure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "The HTTP request is malformed.", retryable: false)
    }

    private func validHeaderName(_ name: String) -> Bool {
        let token = Set("!#$%&'*+-.^_`|~".utf8)
        return !name.isEmpty && name.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5a).contains($0)
                || (0x61...0x7a).contains($0) || token.contains($0)
        }
    }

    private func validHeaderValue(_ value: String) -> Bool {
        value.utf8.allSatisfy { $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7f) }
    }

    private func headerTooLarge() -> APIProtocolFailure {
        APIProtocolFailure(
            status: 413, code: "PAYLOAD_TOO_LARGE",
            message: "The HTTP request headers exceed 64 KiB.", retryable: false)
    }

    private func posix(_ action: String) -> APIProtocolFailure {
        APIProtocolFailure(
            status: 500, code: "INTERNAL", message: "\(action) failed (errno \(errno)).",
            retryable: false)
    }
}
