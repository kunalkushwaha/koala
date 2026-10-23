// koala-broker-example (S03A): a fixed-authority reference host broker.
//
// A guest VM reaches one dedicated loopback listener through its S01
// host-service grant. The listener, not anything in the request, decides which
// VM/run is calling and what it may do. The broker calls one fixed upstream
// over a Unix socket, adding a Keychain credential only on that leg, and
// returns a projected result. It links no Koala library, so it has no access
// to the manager's socket, API or state.
//
// This is developer-owned example software, fixed to one demonstration
// protocol. It is not a general broker, and it does not make arbitrary agents
// or upstreams safe.

#if canImport(Darwin)
import Darwin
import Security
#else
import Glibc  // L08D4: on Linux the credential is a private file (keychainItem below)
#endif
import Foundation

// MARK: - Fixed limits

enum Limits {
    static let maxBody = 64 * 1024
    static let maxHeader = 8 * 1024
    static let maxHeaderLines = 32
    static let maxField = 16 * 1024
    static let inFlight = 4
    static let queued = 8
    static let requestSeconds = 5.0
    static let upstreamSeconds = 8.0
    static let drainSeconds = 2.0
    static let maxTokensPerResult = 100_000
    static let maxCount = 1_000_000
}

enum Operation: String, CaseIterable {
    case complete, count
    var inputKey: String { self == .complete ? "prompt" : "text" }
    var upstreamPath: String { self == .complete ? "/v1/complete" : "/v1/count" }
}

func now() -> Double { Date().timeIntervalSince1970 }

func log(_ line: String) { FileHandle.standardError.write(Data("koala-broker-example: \(line)\n".utf8)) }

// MARK: - Configuration

struct EndpointConfig: Equatable {
    let name: String, vm: String, run: String
    let port: Int
    let operations: Set<Operation>
    let ratePerMinute: Int, tokenBudget: Int
}

struct CredentialRef: Equatable { let service: String, account: String, keychain: String? }

struct Config: Equatable {
    let upstreamSocket: String
    let credential: CredentialRef
    let auditLog: String
    let endpoints: [EndpointConfig]
}

struct ConfigError: Error, CustomStringConvertible { let description: String }

func isInteger(_ value: Any?) -> Int? {
    #if canImport(Darwin)
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          CFNumberIsFloatType(number) == false else { return nil }
    #else
    // L08D4: Linux's JSONSerialization gives booleans objCType "c" and every
    // JSON number with a fraction or exponent "d"; integers are "i" or "q".
    guard let number = value as? NSNumber,
          !["c", "d", "f"].contains(String(cString: number.objCType)) else { return nil }
    #endif
    return number.intValue
}

func exactKeys(_ object: [String: Any], _ required: Set<String>, optional: Set<String> = [], _ what: String) throws {
    let keys = Set(object.keys)
    if let unknown = keys.subtracting(required).subtracting(optional).sorted().first {
        throw ConfigError(description: "\(what): unknown field \(unknown)")
    }
    if let missing = required.subtracting(keys).sorted().first {
        throw ConfigError(description: "\(what): missing field \(missing)")
    }
}

func label(_ value: Any?, _ what: String) throws -> String {
    guard let text = value as? String, (1...64).contains(text.utf8.count),
          text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0)
              || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f })
    else { throw ConfigError(description: "\(what): 1-64 characters of A-Z a-z 0-9 . _ -") }
    return text
}

func absolutePath(_ value: Any?, _ what: String) throws -> String {
    guard let text = value as? String, text.hasPrefix("/"), text.utf8.count < 1024, !text.contains("\0")
    else { throw ConfigError(description: "\(what): an absolute path") }
    return text
}

func loadConfig(path: String) throws -> Config {
    // The file is the broker's authority: a regular file, not a symlink, owned
    // by this user, readable by nobody else.
    var info = stat()
    guard lstat(path, &info) == 0 else { throw ConfigError(description: "config: cannot stat") }
    guard info.st_mode & S_IFMT == S_IFREG else { throw ConfigError(description: "config: not a regular file") }
    guard info.st_uid == getuid() else { throw ConfigError(description: "config: not owned by this user") }
    guard info.st_mode & 0o077 == 0 else { throw ConfigError(description: "config: mode must be 0600") }
    guard info.st_size <= 64 * 1024, let data = FileManager.default.contents(atPath: path),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw ConfigError(description: "config: not a JSON object") }
    try exactKeys(root, ["version", "upstreamSocket", "credential", "auditLog", "endpoints"], "config")
    guard isInteger(root["version"]) == 1 else { throw ConfigError(description: "config: version must be 1") }
    guard let credential = root["credential"] as? [String: Any] else { throw ConfigError(description: "credential: an object") }
    try exactKeys(credential, ["service", "account"], optional: ["keychain"], "credential")
    let reference = CredentialRef(
        service: try label(credential["service"], "credential.service"),
        account: try label(credential["account"], "credential.account"),
        keychain: try credential["keychain"].map { try absolutePath($0, "credential.keychain") })
    guard let list = root["endpoints"] as? [[String: Any]], (1...64).contains(list.count)
    else { throw ConfigError(description: "endpoints: 1-64 objects") }
    var endpoints: [EndpointConfig] = []
    for item in list {
        try exactKeys(item, ["name", "vm", "run", "port", "operations", "ratePerMinute", "tokenBudget"], "endpoint")
        guard let port = isInteger(item["port"]), (1024...65535).contains(port)
        else { throw ConfigError(description: "endpoint.port: 1024-65535") }
        guard let names = item["operations"] as? [String], !names.isEmpty else {
            throw ConfigError(description: "endpoint.operations: a non-empty list")
        }
        var operations = Set<Operation>()
        for name in names {
            guard let operation = Operation(rawValue: name) else { throw ConfigError(description: "unknown operation \(name)") }
            operations.insert(operation)
        }
        guard let rate = isInteger(item["ratePerMinute"]), (1...6000).contains(rate),
              let budget = isInteger(item["tokenBudget"]), (1...100_000_000).contains(budget)
        else { throw ConfigError(description: "endpoint: ratePerMinute 1-6000, tokenBudget 1-100000000") }
        endpoints.append(EndpointConfig(
            name: try label(item["name"], "endpoint.name"), vm: try label(item["vm"], "endpoint.vm"),
            run: try label(item["run"], "endpoint.run"), port: port, operations: operations,
            ratePerMinute: rate, tokenBudget: budget))
    }
    guard Set(endpoints.map(\.name)).count == endpoints.count, Set(endpoints.map(\.port)).count == endpoints.count
    else { throw ConfigError(description: "endpoints: names and ports must be distinct") }
    return Config(
        upstreamSocket: try absolutePath(root["upstreamSocket"], "upstreamSocket"), credential: reference,
        auditLog: try absolutePath(root["auditLog"], "auditLog"), endpoints: endpoints)
}

// MARK: - Credential

/// The credential and the encodings the reflection check looks for. The bytes
/// live only here and in the transient upstream request buffer.
final class Credential: @unchecked Sendable {
    private(set) var forms: [[UInt8]]
    var raw: [UInt8] { forms[0] }

    init(_ reference: CredentialRef) throws {
        #if canImport(Security)
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: reference.service,
            kSecAttrAccount: reference.account, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        if let path = reference.keychain {
            var keychain: SecKeychain?
            let status = SecKeychainOpen(path, &keychain)
            guard status == errSecSuccess, let keychain else { throw ConfigError(description: "credential: keychain \(status)") }
            query[kSecMatchSearchList] = [keychain]
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw ConfigError(description: "credential: keychain lookup failed (\(status))")
        }
        #else
        guard let path = reference.keychain else {
            throw ConfigError(description: "credential: on Linux the keychain is a file; credential.keychain is required")
        }
        let data = try keychainItem(path: path, service: reference.service, account: reference.account)
        #endif
        var bytes = [UInt8](data)
        // It goes into an HTTP header: printable ASCII only, so it cannot
        // inject header lines.
        guard (8...4096).contains(bytes.count), bytes.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            Credential.wipe(&bytes)
            throw ConfigError(description: "credential: 8-4096 printable ASCII characters required")
        }
        let base64 = [UInt8](Data(bytes).base64EncodedString().utf8)
        let hex = bytes.flatMap { byte -> [UInt8] in
            let digits = Array("0123456789abcdef".utf8)
            return [digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        }
        forms = [bytes, base64, hex]
    }

    func appears(in haystack: [UInt8]) -> Bool { forms.contains { contains(haystack, $0) } }

    static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buffer in
            #if canImport(Darwin)
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
            #else
            if let base = buffer.baseAddress { explicit_bzero(base, buffer.count) }
            #endif
        }
    }

    deinit { for index in forms.indices { Credential.wipe(&forms[index]) } }
}

func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let first = needle[0]
    var index = 0
    let last = haystack.count - needle.count
    while index <= last {
        if haystack[index] == first, haystack[index..<(index + needle.count)].elementsEqual(needle) { return true }
        index += 1
    }
    return false
}

// MARK: - Audit

final class Audit: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle

    init(path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ConfigError(description: "auditLog: cannot open (\(errno))") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Metadata only: never request or response content.
    func record(_ fields: [String: Any]) {
        var line = fields
        line["t"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        lock.withLock { handle.write(data + Data("\n".utf8)) }
    }
}

#if !canImport(Security)
/// L08D4: the Linux form of the file keychain koala-broker-fixture makes: a
/// private JSON file, `{"version":1,"items":[{"service","account","secret"}]}`
/// (the secret base64), that only its owner may read (mode 0600, no
/// symbolic link). It holds what the Mac's file keychain holds; it has no
/// per-application access list, so any process of the user could read it.
func keychainItem(path: String, service: String, account: String) throws -> Data {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ConfigError(description: "credential: keychain \(errno)") }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == geteuid(),
          status.st_mode & 0o077 == 0, status.st_size <= 1 << 20 else {
        throw ConfigError(description: "credential: keychain is not a private file")
    }
    var contents = [UInt8](repeating: 0, count: Int(status.st_size))
    var filled = 0
    while filled < contents.count {
        let count = contents.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, $0.count - filled) }
        guard count > 0 else { break }
        filled += count
    }
    guard filled == contents.count,
          let root = try? JSONSerialization.jsonObject(with: Data(contents)) as? [String: Any],
          root["version"] as? Int == 1, let items = root["items"] as? [[String: Any]] else {
        throw ConfigError(description: "credential: keychain is not readable")
    }
    guard let item = items.first(where: { $0["service"] as? String == service && $0["account"] as? String == account }),
          let encoded = item["secret"] as? String, let secret = Data(base64Encoded: encoded) else {
        throw ConfigError(description: "credential: keychain lookup failed (not found)")
    }
    return secret
}
#endif

#if canImport(Darwin)
let systemListen = Darwin.listen
let streamSocket = SOCK_STREAM
#else
let systemListen = Glibc.listen
let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

// MARK: - Sockets

func setTimeouts(_ fd: Int32, seconds: Double) {
    var value = timeval(tv_sec: Int(seconds), tv_usec: numericCast(Int((seconds - Double(Int(seconds))) * 1_000_000)))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif  // Linux: SIGPIPE is ignored for the whole process (Main)
}

/// Waits for input until `deadline`; false on timeout.
func waitReadable(_ fd: Int32, until deadline: Double) -> Bool {
    while true {
        let remaining = deadline - now()
        if remaining <= 0 { return false }
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&entry, 1, Int32(min(remaining, 1) * 1000) + 1)
        if result > 0 { return true }
        if result < 0 && errno != EINTR { return true }  // let read() report it
    }
}

enum ReadOutcome { case ok([UInt8], body: [UInt8]), timeout, closed, tooLarge, bad }

/// Reads one HTTP/1.1 message: headers up to `maxHeader`, then exactly
/// `Content-Length` body bytes up to `maxBody`. Never reads past the limits.
func readMessage(_ fd: Int32, deadline: Double) -> ReadOutcome {
    var buffer: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    var headerEnd: Int?
    while headerEnd == nil {
        guard waitReadable(fd, until: deadline) else { return .timeout }
        let count = read(fd, &chunk, min(chunk.count, Limits.maxHeader + Limits.maxBody + 4 - buffer.count))
        if count <= 0 { return .closed }
        buffer += chunk[0..<count]
        if let end = findHeaderEnd(buffer) { headerEnd = end }
        else if buffer.count > Limits.maxHeader { return .tooLarge }
    }
    let head = Array(buffer[0..<headerEnd!])
    guard head.count <= Limits.maxHeader else { return .tooLarge }
    guard let text = String(bytes: head, encoding: .utf8) else { return .bad }
    let lines = text.components(separatedBy: "\r\n")
    guard lines.count <= Limits.maxHeaderLines + 1 else { return .tooLarge }
    var length: Int?
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { return .bad }
        let name = line[..<colon].lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if name == "transfer-encoding" || name == "expect" { return .bad }
        if name == "content-length" {
            guard length == nil, !value.isEmpty, value.count <= 12, value.allSatisfy(\.isASCII),
                  value.allSatisfy(\.isNumber), let parsed = Int(value) else { return .bad }
            length = parsed
        }
    }
    guard let bodyLength = length else { return .bad }  // length-prefixed only
    if bodyLength > Limits.maxBody { return .tooLarge }
    var body = Array(buffer[(headerEnd! + 4)...])
    while body.count < bodyLength {
        guard waitReadable(fd, until: deadline) else { return .timeout }
        let count = read(fd, &chunk, chunk.count)
        if count <= 0 { return .closed }
        body += chunk[0..<count]
        if body.count > Limits.maxBody { return .tooLarge }
    }
    if body.count != bodyLength { return .bad }  // extra bytes: one request per connection
    return .ok(head, body: body)
}

func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(bytes.count - 4) where bytes[index] == 13 && bytes[index + 1] == 10
        && bytes[index + 2] == 13 && bytes[index + 3] == 10 { return index }
    return nil
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written <= 0 { return false }
        offset += written
    }
    return true
}

func listen(port: Int) throws -> Int32 {
    let fd = socket(AF_INET, streamSocket, 0)
    guard fd >= 0 else { throw ConfigError(description: "socket: \(errno)") }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")  // loopback only; S01 grants carry guests here
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, systemListen(fd, 16) == 0 else {
        let code = errno; close(fd)
        throw ConfigError(description: "listen 127.0.0.1:\(port): \(code)")
    }
    return fd
}

func connectUnix(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, streamSocket, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in bytes.enumerated() { buffer[index] = byte }
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { close(fd); return nil }
    return fd
}

// MARK: - Responses

struct Reply {
    let status: Int, outcome: String, body: [String: Any]

    static func error(_ status: Int, _ code: String) -> Reply {
        Reply(status: status, outcome: code, body: ["version": 1, "error": ["code": code]])
    }

    func bytes() -> [UInt8] {
        let payload = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
                      408: "Request Timeout", 413: "Content Too Large", 429: "Too Many Requests", 502: "Bad Gateway",
                      503: "Service Unavailable", 504: "Gateway Timeout"][status] ?? "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        return Array(head.utf8) + Array(payload)
    }
}

// MARK: - Endpoint

final class Endpoint: @unchecked Sendable {
    let config: EndpointConfig
    private let broker: Broker
    private let lock = NSLock()
    private let slots = DispatchSemaphore(value: Limits.inFlight)
    private var listener: Int32 = -1
    private var connections = 0
    private var revoked = false
    private var acceptDone = false
    private var upstreamSockets = Set<Int32>()
    private var bucket: Double
    private var bucketTime = now()
    private var tokensUsed = 0

    init(_ config: EndpointConfig, broker: Broker) throws {
        self.config = config
        self.broker = broker
        bucket = Double(config.ratePerMinute)
        listener = try listen(port: config.port)
    }

    func start() {
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "accept-\(config.name)"
        thread.start()
    }

    private func acceptLoop() {
        while !lock.withLock({ revoked }) {
            var entry = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&entry, 1, 100) > 0 else { continue }
            if lock.withLock({ revoked }) { break }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { usleep(50_000); continue }  // e.g. EMFILE: back off, don't spin
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            setTimeouts(client, seconds: 1)
            let admitted = lock.withLock { () -> Bool in
                guard connections < Limits.inFlight + Limits.queued else { return false }
                connections += 1
                return true
            }
            guard admitted else {
                // Over the queue bound: answer at once and close, without a thread.
                let reply = Reply.error(429, "busy")
                _ = writeAll(client, reply.bytes())
                close(client)
                broker.audit.record(auditFields(operation: nil, reply: reply, requestBytes: 0, responseBytes: 0, upstreamMs: nil, started: now()))
                continue
            }
            let thread = Thread { [self] in
                handle(client)
                close(client)
                lock.withLock { connections -= 1 }
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
        lock.withLock { acceptDone = true }
    }

    private func auditFields(operation: Operation?, reply: Reply, requestBytes: Int, responseBytes: Int,
                             upstreamMs: Int?, started: Double) -> [String: Any] {
        ["endpoint": config.name, "vm": config.vm, "run": config.run,
         "operation": operation.map { $0.rawValue as Any } ?? NSNull(), "outcome": reply.outcome, "status": reply.status,
         "requestBytes": requestBytes, "responseBytes": responseBytes,
         "upstreamMs": upstreamMs.map { $0 as Any } ?? NSNull(), "totalMs": Int((now() - started) * 1000)]
    }

    private func handle(_ client: Int32) {
        let started = now()
        var operation: Operation?
        var requestBytes = 0
        var upstreamMs: Int?
        let reply: Reply = {
            let message = readMessage(client, deadline: started + Limits.requestSeconds)
            guard case .ok(let head, let body) = message else {
                switch message {
                case .timeout: return .error(408, "request_timeout")
                case .tooLarge: return .error(413, "too_large")
                case .closed: return .error(400, "closed")
                default: return .error(400, "bad_request")
                }
            }
            requestBytes = head.count + body.count
            if lock.withLock({ revoked }) { return .error(503, "revoked") }
            let parsed = parseRequest(head: head, body: body)
            let request: Request
            switch parsed {
            case .success(let value): request = value
            case .failure(let refusal): return .error(refusal.status, refusal.code)
            }
            operation = request.operation
            guard config.operations.contains(request.operation) else { return .error(403, "operation_not_allowed") }
            if let refusal = admit() { return refusal }
            // Wait for one of the endpoint's in-flight slots, bounded.
            let queueDeadline = now() + Limits.upstreamSeconds
            var gotSlot = false
            while now() < queueDeadline {
                if lock.withLock({ revoked }) { return .error(503, "revoked") }
                if slots.wait(timeout: .now() + 0.1) == .success { gotSlot = true; break }
            }
            guard gotSlot else { return .error(429, "busy") }
            defer { slots.signal() }
            let upstreamStarted = now()
            defer { upstreamMs = Int((now() - upstreamStarted) * 1000) }
            return callUpstream(request)
        }()
        var bytes = reply.bytes()
        var final = reply
        if reply.status == 200, broker.credential.appears(in: bytes) {
            final = .error(502, "credential_reflected")
            bytes = final.bytes()
        }
        if reply.outcome != "closed" { _ = writeAll(client, bytes) }
        broker.audit.record(auditFields(operation: operation, reply: final, requestBytes: requestBytes,
                                        responseBytes: bytes.count, upstreamMs: upstreamMs, started: started))
    }

    /// Rate bucket and token budget, both owned by this endpoint.
    private func admit() -> Reply? {
        lock.withLock {
            let time = now()
            let rate = Double(config.ratePerMinute)
            bucket = min(rate, bucket + (time - bucketTime) * rate / 60)
            bucketTime = time
            if tokensUsed >= config.tokenBudget { return .error(429, "budget_exhausted") }
            if bucket < 1 { return .error(429, "rate_limited") }
            bucket -= 1
            return nil
        }
    }

    struct Request { let operation: Operation, value: String }

    private func parseRequest(head: [UInt8], body: [UInt8]) -> Result<Request, Refusal> {
        let requestLine = String(decoding: head.prefix { $0 != 13 }, as: UTF8.self)
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { return .failure(Refusal(400, "bad_request")) }
        guard parts[1] == "/v1/invoke" else { return .failure(Refusal(404, "not_found")) }
        guard parts[0] == "POST" else { return .failure(Refusal(405, "method_not_allowed")) }
        let contentTypes = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n").dropFirst()
            .filter { $0.lowercased().hasPrefix("content-type:") }
            .map { $0.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces).lowercased() }
        guard contentTypes == ["application/json"] else { return .failure(Refusal(400, "content_type")) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else {
            return .failure(Refusal(400, "bad_json"))
        }
        if Set(object.keys) != ["version", "operation", "input"] {
            return .failure(Refusal(400, Set(object.keys).isSubset(of: ["version", "operation", "input"]) ? "missing_field" : "unknown_field"))
        }
        guard isInteger(object["version"]) == 1 else { return .failure(Refusal(400, "version")) }
        guard let name = object["operation"] as? String, let operation = Operation(rawValue: name) else {
            return .failure(Refusal(400, "unknown_operation"))
        }
        guard let input = object["input"] as? [String: Any] else { return .failure(Refusal(400, "bad_input")) }
        guard Set(input.keys) == [operation.inputKey] else {
            return .failure(Refusal(400, input.keys.allSatisfy { $0 == operation.inputKey } ? "missing_field" : "unknown_field"))
        }
        guard let value = input[operation.inputKey] as? String, value.utf8.count <= Limits.maxField else {
            return .failure(Refusal(400, "bad_input"))
        }
        return .success(Request(operation: operation, value: value))
    }

    private func callUpstream(_ request: Request) -> Reply {
        guard let upstream = connectUnix(broker.upstreamSocket) else { return .error(503, "upstream_unavailable") }
        setTimeouts(upstream, seconds: 1)
        let registered = lock.withLock { () -> Bool in
            if revoked { return false }
            upstreamSockets.insert(upstream)
            return true
        }
        defer {
            lock.withLock { _ = upstreamSockets.remove(upstream) }
            close(upstream)
        }
        guard registered else { return .error(503, "revoked") }
        let deadline = now() + Limits.upstreamSeconds
        guard let payload = try? JSONSerialization.data(withJSONObject: [request.operation.inputKey: request.value]) else {
            return .error(400, "bad_input")
        }
        // The credential is spliced into this buffer only, which is wiped
        // after it is written.
        var message = Array("POST \(request.operation.upstreamPath) HTTP/1.1\r\nHost: upstream\r\nAuthorization: Bearer ".utf8)
        message += broker.credential.raw
        message += Array("\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
        message += Array(payload)
        let sent = writeAll(upstream, message)
        Credential.wipe(&message)
        guard sent else { return lock.withLock({ revoked }) ? .error(503, "revoked") : .error(502, "upstream_error") }
        let response = readMessage(upstream, deadline: deadline)
        if lock.withLock({ revoked }) { return .error(503, "revoked") }
        switch response {
        case .timeout: return .error(504, "upstream_timeout")
        case .tooLarge: return .error(502, "upstream_too_large")
        case .closed, .bad: return .error(502, "upstream_malformed")
        case .ok(let head, let body):
            let statusLine = String(decoding: head.prefix { $0 != 13 }, as: UTF8.self).split(separator: " ")
            guard statusLine.count >= 2, statusLine[0] == "HTTP/1.1", let status = Int(statusLine[1]) else {
                return .error(502, "upstream_malformed")
            }
            if (300...399).contains(status) { return .error(502, "upstream_redirect") }  // never followed
            guard status == 200 else { return .error(502, "upstream_error") }
            if broker.credential.appears(in: body) { return .error(502, "credential_reflected") }
            return project(request.operation, body)
        }
    }

    /// Keeps only the allowlisted result fields; drops every header and any
    /// other field the upstream sent.
    private func project(_ operation: Operation, _ body: [UInt8]) -> Reply {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else {
            return .error(502, "upstream_malformed")
        }
        let result: [String: Any]
        let cost: Int
        switch operation {
        case .complete:
            guard let output = object["output"] as? String, output.utf8.count <= Limits.maxField,
                  let tokens = isInteger(object["tokens"]), (0...Limits.maxTokensPerResult).contains(tokens)
            else { return .error(502, "upstream_malformed") }
            result = ["output": output, "tokens": tokens]
            cost = tokens
        case .count:
            guard let count = isInteger(object["count"]), (0...Limits.maxCount).contains(count) else {
                return .error(502, "upstream_malformed")
            }
            result = ["count": count]
            cost = 1
        }
        lock.withLock { tokensUsed += cost }
        return Reply(status: 200, outcome: "ok", body: ["version": 1, "operation": operation.rawValue, "result": result])
    }

    /// Stop admission, cancel in-flight upstream calls, drain boundedly, then
    /// close the listener.
    func revoke(reason: String) {
        let cancelled = lock.withLock { () -> Int in
            revoked = true
            for socket in upstreamSockets { shutdown(socket, Int32(SHUT_RDWR)) }
            return upstreamSockets.count
        }
        let started = now()
        while now() - started < Limits.drainSeconds && lock.withLock({ connections > 0 || !acceptDone }) {
            usleep(20_000)
        }
        let (remaining, acceptExited) = lock.withLock { (connections, acceptDone) }
        while !lock.withLock({ acceptDone }) { usleep(20_000) }  // the accept loop polls every 100 ms
        close(listener)
        broker.audit.record([
            "endpoint": config.name, "vm": config.vm, "run": config.run, "operation": NSNull(),
            "outcome": "endpoint_revoked", "reason": reason, "cancelledUpstream": cancelled,
            "remainingConnections": remaining, "acceptStopped": acceptExited,
            "drainMs": Int((now() - started) * 1000),
        ])
    }
}

struct Refusal: Error {
    let status: Int, code: String
    init(_ status: Int, _ code: String) { self.status = status; self.code = code }
}

// MARK: - Broker

final class Broker: @unchecked Sendable {
    let configPath: String
    let upstreamSocket: String
    let credential: Credential
    let audit: Audit
    private var config: Config
    private var endpoints: [String: Endpoint] = [:]
    private let queue = DispatchQueue(label: "broker.control")

    init(configPath: String) throws {
        self.configPath = configPath
        config = try loadConfig(path: configPath)
        upstreamSocket = config.upstreamSocket
        audit = try Audit(path: config.auditLog)
        credential = try Credential(config.credential)
    }

    func start() throws {
        for item in config.endpoints {
            let endpoint = try Endpoint(item, broker: self)
            endpoints[item.name] = endpoint
            endpoint.start()
        }
        log("ready endpoints=\(endpoints.count)")
    }

    func reload() {
        queue.async { [self] in
            let next: Config
            do { next = try loadConfig(path: configPath) } catch {
                log("reload refused: \(error)"); return
            }
            guard next.upstreamSocket == config.upstreamSocket, next.credential == config.credential,
                  next.auditLog == config.auditLog
            else { log("reload refused: upstream, credential and audit log cannot change"); return }
            let wanted = Dictionary(uniqueKeysWithValues: next.endpoints.map { ($0.name, $0) })
            for (name, endpoint) in endpoints where wanted[name] != endpoint.config {
                endpoint.revoke(reason: wanted[name] == nil ? "removed" : "changed")
                endpoints[name] = nil
            }
            for (name, item) in wanted where endpoints[name] == nil {
                do {
                    let endpoint = try Endpoint(item, broker: self)
                    endpoints[name] = endpoint
                    endpoint.start()
                } catch { log("endpoint \(name) not started: \(error)") }
            }
            config = next
            log("reloaded endpoints=\(endpoints.count)")
        }
    }

    func stop() {
        queue.async { [self] in
            for endpoint in endpoints.values { endpoint.revoke(reason: "stopped") }
            endpoints = [:]
            log("stopped")
            exit(0)
        }
    }
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count == 2, arguments[1].hasPrefix("/") else {
    log("usage: koala-broker-example /absolute/path/config.json")
    exit(2)
}
signal(SIGPIPE, SIG_IGN)
// Up to 64 endpoints x (12 connections + 4 upstream sockets) plus listeners;
// the default soft limit of 256 is too low for that.
#if canImport(Darwin)
let openFiles = RLIMIT_NOFILE
#else
let openFiles = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)  // an enum in Glibc
#endif
var files = rlimit()
if getrlimit(openFiles, &files) == 0 && files.rlim_cur < 4096 {
    files.rlim_cur = min(4096, files.rlim_max)
    setrlimit(openFiles, &files)
}
signal(SIGHUP, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let broker: Broker
do {
    broker = try Broker(configPath: arguments[1])
    try broker.start()
} catch {
    log("refused: \(error)")
    exit(1)
}
let hup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
hup.setEventHandler { broker.reload() }
hup.resume()
var stops: [DispatchSourceSignal] = []
for number in [SIGTERM, SIGINT] {
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { broker.stop() }
    source.resume()
    stops.append(source)
}
dispatchMain()
