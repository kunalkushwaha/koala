import KoalaSystem
import Foundation
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

// W07B3A: the bounded Unix-socket client of the Koala manager API. Command
// parsing and rendering stay in the CLI; this is the SDK boundary.

public enum KoalaPaths {
    /// `<DARWIN_USER_TEMP_DIR>/koala/manager.sock` (on Linux
    /// `$XDG_RUNTIME_DIR/koala/manager.sock`): a short, user-private runtime
    /// path (docs/design.md, docs/linux-host.md). The manager listens here.
    public static var defaultSocket: URL {
        let base = userRuntimeDirectory() ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("koala", isDirectory: true)
            .appendingPathComponent("manager.sock")
    }
}

public enum KoalaClientError: Error, Equatable, Sendable {
    /// The socket path is not a current-user socket in a private directory.
    case untrustedSocket(String)
    /// Nothing was sent: the request certainly had no effect.
    case unavailable(String)
    /// The request may have reached the server; its outcome is unknown.
    case uncertain(String)
    case timeout
    case malformedResponse(String)
    case responseTooLarge
    case api(status: Int, code: String, message: String, retryable: Bool,
             requestID: String?, details: [String: String])
}

public struct KoalaHTTPResponse: Sendable {
    public let status: Int
    /// Lowercased header names.
    public let headers: [String: String]
    public let body: Data

    public func json() throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw KoalaClientError.malformedResponse("expected a JSON object")
        }
        return object
    }
}

public struct KoalaClientConfiguration: Sendable {
    public var socket: URL
    public var connectTimeout: TimeAmount
    public var requestTimeout: TimeAmount
    public var maximumHeaderBytes: Int
    public var maximumBodyBytes: Int

    public init(socket: URL = KoalaPaths.defaultSocket,
                connectTimeout: TimeAmount = .seconds(5),
                requestTimeout: TimeAmount = .seconds(60),
                maximumHeaderBytes: Int = 64 * 1024,
                maximumBodyBytes: Int = 4 * 1024 * 1024) {
        self.socket = socket; self.connectTimeout = connectTimeout
        self.requestTimeout = requestTimeout
        self.maximumHeaderBytes = maximumHeaderBytes; self.maximumBodyBytes = maximumBodyBytes
    }
}

public final class KoalaClient: Sendable {
    public let configuration: KoalaClientConfiguration

    public init(configuration: KoalaClientConfiguration = KoalaClientConfiguration()) {
        self.configuration = configuration
    }

    // MARK: Socket identity

    /// The socket must be a socket owned by this user, in a directory owned
    /// by this user with no group/other permission bits; nothing is followed.
    public static func verifySocket(_ url: URL) throws {
        let path = url.path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw KoalaClientError.unavailable("no manager socket at \(path)")
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw KoalaClientError.untrustedSocket("not a socket owned by this user: \(path)")
        }
        var directory = stat()
        let parent = url.deletingLastPathComponent().path
        guard lstat(parent, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else {
            throw KoalaClientError.untrustedSocket("socket directory is not private: \(parent)")
        }
        guard path.utf8.count < 104 else {
            throw KoalaClientError.untrustedSocket("socket path too long")
        }
    }

    // MARK: Requests

    /// One bounded HTTP/1.1 exchange on a fresh connection.
    public func send(
        method: String, path: String, headers: [String: String] = [:], body: Data? = nil,
        contentType: String = "application/json"
    ) async throws -> KoalaHTTPResponse {
        try Self.verifySocket(configuration.socket)
        let group = MultiThreadedEventLoopGroup.singleton
        let configuration = self.configuration
        let collector = ResponseCollector(
            maximumHeaderBytes: configuration.maximumHeaderBytes,
            maximumBodyBytes: configuration.maximumBodyBytes,
            promise: group.next().makePromise(of: KoalaHTTPResponse.self))
        let channel: Channel
        do {
            channel = try await ClientBootstrap(group: group)
                .connectTimeout(configuration.connectTimeout)
                .channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers().flatMap {
                        channel.pipeline.addHandler(collector)
                    }
                }
                .connect(unixDomainSocketPath: configuration.socket.path).get()
        } catch {
            // L07G5: the collector's promise is completed on every path; a
            // stale socket (a manager that stopped) left it pending, and NIO
            // traps on a leaked promise in debug builds.
            let failure = KoalaClientError.unavailable("cannot connect to the manager: \(error)")
            collector.fail(failure)
            throw failure
        }
        let timeout = channel.eventLoop.scheduleTask(in: configuration.requestTimeout) {
            collector.fail(KoalaClientError.timeout)
            channel.close(promise: nil)
        }
        defer { timeout.cancel() }
        var head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: path)
        head.headers.add(name: "Host", value: "koala")
        head.headers.add(name: "Connection", value: "close")
        for (name, value) in headers { head.headers.add(name: name, value: value) }
        if let body {
            head.headers.add(name: "Content-Type", value: contentType)
            head.headers.add(name: "Content-Length", value: String(body.count))
        } else if method != "GET" {
            // Without a length NIO frames a bodyless POST as chunked, which the
            // server refuses (W09A2B: `file-transfers/{id}/cancel`).
            head.headers.add(name: "Content-Length", value: "0")
        }
        do {
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            if let body {
                var buffer = channel.allocator.buffer(capacity: body.count)
                buffer.writeBytes(body)
                channel.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
            }
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
        } catch {
            channel.close(promise: nil)
            // The bytes may already have reached the server.
            throw KoalaClientError.uncertain("request write failed: \(error)")
        }
        do {
            let response = try await collector.result.get()
            channel.close(promise: nil)
            return response
        } catch let error as KoalaClientError {
            channel.close(promise: nil)
            throw error
        } catch {
            channel.close(promise: nil)
            throw KoalaClientError.uncertain("response lost: \(error)")
        }
    }

    /// Sends and decodes the versioned error envelope for non-2xx statuses.
    public func call(
        method: String, path: String, headers: [String: String] = [:], body: Data? = nil,
        contentType: String = "application/json"
    ) async throws -> KoalaHTTPResponse {
        let response = try await send(method: method, path: path, headers: headers, body: body,
                                      contentType: contentType)
        guard (200..<300).contains(response.status) else {
            throw Self.apiError(response)
        }
        return response
    }

    static func apiError(_ response: KoalaHTTPResponse) -> KoalaClientError {
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let code = error["code"] as? String else {
            return .malformedResponse("status \(response.status) without an error envelope")
        }
        let details = (error["details"] as? [String: Any] ?? [:]).compactMapValues { "\($0)" }
        return .api(status: response.status, code: code,
                    message: error["message"] as? String ?? "",
                    retryable: error["retryable"] as? Bool ?? false,
                    requestID: error["requestId"] as? String, details: details)
    }

    // MARK: Typed operations

    public func system() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/system").json()
    }

    /// W18: `GET /v1/system/status`: capacity for new VMs, the audit copy and
    /// the manager's version, as they are now.
    public func systemStatus() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/system/status").json()
    }

    public func operation(id: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/operations/\(Self.segment(id))").json()
    }

    /// C37 (#413): a VM name's latest creates, newest first.
    public func recentCreates(name: String) async throws -> [[String: Any]] {
        let page = try await call(method: "GET", path: "/v1/operations?" + Self.encode(["kind": "vm.create", "name": name])).json()
        return page["items"] as? [[String: Any]] ?? []
    }

    /// Every VM, following cursors.
    public func listVMs() async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var cursor: String?
        for _ in 0..<1_000 {
            var path = "/v1/vms?limit=200"
            if let cursor { path += "&cursor=\(Self.query(cursor))" }
            let page = try await call(method: "GET", path: path).json()
            items += page["items"] as? [[String: Any]] ?? []
            guard let next = page["nextCursor"] as? String else { return items }
            cursor = next
        }
        throw KoalaClientError.malformedResponse("unbounded VM listing")
    }

    public func inspectVM(id: String) async throws -> (vm: [String: Any], etag: String?) {
        let response = try await call(method: "GET", path: "/v1/vms/\(Self.segment(id))")
        return (try response.json(), response.headers["etag"])
    }

    public func createVM(spec: Data, idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/vms",
                       headers: ["Idempotency-Key": idempotencyKey], body: spec).json()
    }

    public func lifecycle(_ action: String, id: String, idempotencyKey: String,
                          ifMatch: String? = nil) async throws -> [String: Any] {
        var headers = ["Idempotency-Key": idempotencyKey]
        if let ifMatch { headers["If-Match"] = ifMatch }
        return try await call(method: "POST", path: "/v1/vms/\(Self.segment(id))/\(action)",
                              headers: headers, body: Data("{}".utf8)).json()
    }

    /// `PUT /v1/vms/{id}/spec`: a stopped VM's new spec, bound to `ifMatch`.
    public func replaceSpec(id: String, spec: Data, ifMatch: String?, idempotencyKey: String)
        async throws -> [String: Any] {
        var headers = ["Idempotency-Key": idempotencyKey]
        if let ifMatch { headers["If-Match"] = ifMatch }
        return try await call(method: "PUT", path: "/v1/vms/\(Self.segment(id))/spec",
                              headers: headers, body: spec).json()
    }

    public func removeVM(id: String, ifMatch: String?) async throws -> [String: Any] {
        try await call(method: "DELETE", path: "/v1/vms/\(Self.segment(id))",
                       headers: ifMatch.map { ["If-Match": $0] } ?? [:]).json()
    }

    public func listImages() async throws -> Any {
        try JSONSerialization.jsonObject(with: try await call(method: "GET", path: "/v1/images").body)
    }

    public func pullImage(reference: String, registryLogin: String?,
                          idempotencyKey: String) async throws -> [String: Any] {
        var body: [String: Any] = ["reference": reference]
        if let registryLogin { body["registryLoginId"] = registryLogin }
        return try await call(
            method: "POST", path: "/v1/images/pull", headers: ["Idempotency-Key": idempotencyKey],
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])).json()
    }

    public func pruneImages(idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/images/prune",
                       headers: ["Idempotency-Key": idempotencyKey], body: Data("{}".utf8)).json()
    }

    public func runtimeUpdate(id: String, bundle: String, rollback: Bool, ifMatch: String?,
                              idempotencyKey: String) async throws -> [String: Any] {
        var body: [String: Any] = ["bundleDigest": bundle]
        if rollback { body["rollback"] = true }
        var headers = ["Idempotency-Key": idempotencyKey]
        if let ifMatch { headers["If-Match"] = ifMatch }
        return try await call(
            method: "POST", path: "/v1/vms/\(Self.segment(id))/runtime-updates", headers: headers,
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])).json()
    }

    // MARK: Logs (W08B1)

    // MARK: Executions and jobs (W09A1)

    /// `POST /v1/vms/{id}/executions`; the receipt carries `executionId`.
    public func createExecution(vmID: String, body: [String: Any], idempotencyKey: String)
        async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/vms/\(Self.segment(vmID))/executions",
                       headers: ["Idempotency-Key": idempotencyKey],
                       body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])).json()
    }

    public func execution(id: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/executions/\(Self.segment(id))").json()
    }

    public func cancelExecution(id: String, idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/executions/\(Self.segment(id))/cancel",
                       headers: ["Idempotency-Key": idempotencyKey], body: Data("{}".utf8)).json()
    }

    // MARK: Registry logins and named secrets (W09A3)

    /// `POST /v1/registry-logins`; the view carries `uploadId` and `registryId`.
    public func beginRegistryLogin(registry: String, username: String, idempotencyKey: String)
        async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/registry-logins",
                       headers: ["Idempotency-Key": idempotencyKey],
                       body: try JSONSerialization.data(withJSONObject: ["registry": registry, "username": username],
                                                        options: [.sortedKeys])).json()
    }

    /// `PUT /v1/credential-uploads/{id}`: the single-use binary credential.
    public func uploadCredential(uploadID: String, credential: Data) async throws -> [String: Any] {
        try await call(method: "PUT", path: "/v1/credential-uploads/\(Self.segment(uploadID))",
                       body: credential, contentType: "application/octet-stream").json()
    }

    public func credentialUpload(id: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/credential-uploads/\(Self.segment(id))").json()
    }

    public func deleteRegistryLogin(id: String) async throws {
        _ = try await call(method: "DELETE", path: "/v1/registry-logins/\(Self.segment(id))")
    }

    /// `POST /v1/secrets/{name}`: a whole-value replace; the answer is metadata only.
    public func setSecret(name: String, value: Data) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/secrets/\(Self.segment(name))",
                       body: value, contentType: "application/octet-stream").json()
    }

    public func secret(name: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/secrets/\(Self.segment(name))").json()
    }

    public func deleteSecret(name: String) async throws {
        _ = try await call(method: "DELETE", path: "/v1/secrets/\(Self.segment(name))")
    }

    /// B01A2b: `POST /v1/broker/credentials/{name}`; koala-broker writes it.
    public func setCredential(name: String, value: Data) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/broker/credentials/\(Self.segment(name))",
                       body: value, contentType: "application/octet-stream").json()
    }

    public func credential(name: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/broker/credentials/\(Self.segment(name))").json()
    }

    // B01A2c: broker policies.
    public func putPolicy(name: String, document: Data) async throws -> [String: Any] {
        try await call(method: "PUT", path: "/v1/broker/policies/\(Self.segment(name))", body: document).json()
    }

    public func policies() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/broker/policies").json()
    }

    public func policy(name: String) async throws -> Data {
        try await call(method: "GET", path: "/v1/broker/policies/\(Self.segment(name))").body
    }

    public func deletePolicy(name: String) async throws {
        _ = try await call(method: "DELETE", path: "/v1/broker/policies/\(Self.segment(name))")
    }

    public func setPolicy(name: String, enabled: Bool) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/broker/policies/\(Self.segment(name))/\(enabled ? "enable" : "disable")").json()
    }

    /// B01F2: what the broker refused under a policy (memory only).
    public func policyRefusals(name: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/broker/policies/\(Self.segment(name))/refusals").json()
    }

    /// B01A2b2: read every policy's credential again, then the policy list.
    public func checkPolicies() async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/broker/check").json()
    }

    public func brokerStatus() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/broker/status").json()
    }

    public func deleteCredential(name: String) async throws {
        _ = try await call(method: "DELETE", path: "/v1/broker/credentials/\(Self.segment(name))")
    }

    /// `POST /v1/vms/{id}/file-transfers`; the answer is the transfer view.
    public func createFileTransfer(vmID: String, body: [String: Any], idempotencyKey: String)
        async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/vms/\(Self.segment(vmID))/file-transfers",
                       headers: ["Idempotency-Key": idempotencyKey],
                       body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])).json()
    }

    public func fileTransfer(id: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/file-transfers/\(Self.segment(id))").json()
    }

    /// A transfer that is already terminal answers 409 `TRANSFER_TERMINAL`.
    public func cancelFileTransfer(id: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/file-transfers/\(Self.segment(id))/cancel").json()
    }

    /// `POST /v1/jobs`; the receipt carries `vmId`, `runId` and `executionId`.
    public func submitJob(spec: Data, idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/jobs",
                       headers: ["Idempotency-Key": idempotencyKey], body: spec).json()
    }

    // MARK: Volumes and stats (W09A2A)

    public func volumes() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/volumes").json()
    }

    public func createVolume(name: String, sizeMiB: Int64, idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "POST", path: "/v1/volumes", headers: ["Idempotency-Key": idempotencyKey],
                       body: try JSONSerialization.data(withJSONObject: ["name": name, "sizeMiB": sizeMiB],
                                                        options: [.sortedKeys])).json()
    }

    public func deleteVolume(id: String, idempotencyKey: String) async throws -> [String: Any] {
        try await call(method: "DELETE", path: "/v1/volumes/\(Self.segment(id))",
                       headers: ["Idempotency-Key": idempotencyKey]).json()
    }

    /// `GET /v1/vms/{id}/stats`: reservations, host usage and guest figures.
    public func stats(vmID: String) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/vms/\(Self.segment(vmID))/stats").json()
    }

    /// W17A: `GET /v1/stats`: every VM with a live run.
    public func allStats() async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/stats").json()
    }

    public func logsPage(vmID: String, query: [String: String]) async throws -> [String: Any] {
        try await call(method: "GET", path: "/v1/vms/\(Self.segment(vmID))/logs?" + Self.encode(query)).json()
    }

    /// Follows `GET /v1/vms/{id}/logs?follow=true`: one JSON object per line,
    /// each line bounded to 1 MiB. There is no overall timeout; the server
    /// ends the stream, or the caller cancels it.
    /// Yields each line's bytes, already checked to be a JSON object.
    public func followLogs(vmID: String, query: [String: String])
        -> AsyncThrowingStream<Data, Error> {
        var parameters = query
        parameters["follow"] = "true"
        return stream(path: "/v1/vms/\(Self.segment(vmID))/logs?" + Self.encode(parameters),
                      headers: [:], framing: .ndjson)
    }

    /// Follows `GET /v1/events`: yields each SSE event block (without the
    /// blank line), each bounded to 64 KiB.
    public func followEvents(query: [String: String], lastEventID: String? = nil)
        -> AsyncThrowingStream<Data, Error> {
        stream(path: "/v1/events" + (query.isEmpty ? "" : "?" + Self.encode(query)),
               headers: lastEventID.map { ["Last-Event-ID": $0] } ?? [:], framing: .sse)
    }

    private func stream(path: String, headers: [String: String], framing: LineStreamHandler.Framing)
        -> AsyncThrowingStream<Data, Error> {
        let configuration = self.configuration
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Self.verifySocket(configuration.socket)
                    let group = MultiThreadedEventLoopGroup.singleton
                    let lines = LineStreamHandler(continuation: continuation, framing: framing,
                                                  maximumErrorBytes: configuration.maximumBodyBytes)
                    let channel = try await ClientBootstrap(group: group)
                        .connectTimeout(configuration.connectTimeout)
                        .channelInitializer { channel in
                            channel.pipeline.addHTTPClientHandlers().flatMap { channel.pipeline.addHandler(lines) }
                        }
                        .connect(unixDomainSocketPath: configuration.socket.path).get()
                    var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
                    head.headers.add(name: "Host", value: "koala")
                    head.headers.add(name: "Connection", value: "close")
                    for (name, value) in headers { head.headers.add(name: name, value: value) }
                    channel.write(HTTPClientRequestPart.head(head), promise: nil)
                    try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
                    try await withTaskCancellationHandler {
                        try await channel.closeFuture.get()
                    } onCancel: { channel.close(promise: nil) }
                } catch {
                    continuation.finish(throwing: KoalaClientError.unavailable("\(error)"))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func encode(_ query: [String: String]) -> String {
        query.sorted { $0.key < $1.key }.map { "\(Self.query($0.key))=\(Self.query($0.value))" }
            .joined(separator: "&")
    }

    static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["-", ".", "_"])) ?? ""
    }

    static func query(_ value: String) -> String { segment(value) }
}

/// Collects one bounded response.
private final class ResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let maximumHeaderBytes: Int
    private let maximumBodyBytes: Int
    private let promise: EventLoopPromise<KoalaHTTPResponse>
    private var head: HTTPResponseHead?
    private var body = Data()
    private var done = false

    var result: EventLoopFuture<KoalaHTTPResponse> { promise.futureResult }

    init(maximumHeaderBytes: Int, maximumBodyBytes: Int,
         promise: EventLoopPromise<KoalaHTTPResponse>) {
        self.maximumHeaderBytes = maximumHeaderBytes; self.maximumBodyBytes = maximumBodyBytes
        self.promise = promise
    }

    func fail(_ error: Error) {
        guard !done else { return }
        done = true
        promise.fail(error)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !done else { return }
        switch unwrapInboundIn(data) {
        case .head(let value):
            let size = value.headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
            guard size <= maximumHeaderBytes else {
                fail(KoalaClientError.responseTooLarge); context.close(promise: nil); return
            }
            if let declared = value.headers.first(name: "content-length").flatMap(Int.init),
               declared > maximumBodyBytes {
                fail(KoalaClientError.responseTooLarge); context.close(promise: nil); return
            }
            head = value
        case .body(var buffer):
            guard buffer.readableBytes + body.count <= maximumBodyBytes else {
                fail(KoalaClientError.responseTooLarge); context.close(promise: nil); return
            }
            body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            guard let head else {
                fail(KoalaClientError.malformedResponse("no status line")); return
            }
            done = true
            var headers: [String: String] = [:]
            for (name, value) in head.headers { headers[name.lowercased()] = value }
            promise.succeed(KoalaHTTPResponse(status: Int(head.status.code), headers: headers, body: body))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if error is HTTPParserError || error is NIOTooManyBytesError {
            fail(KoalaClientError.malformedResponse("\(error)"))
        } else {
            fail(KoalaClientError.uncertain("\(error)"))
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if head == nil {
            fail(KoalaClientError.uncertain("connection closed before a response"))
        } else {
            fail(KoalaClientError.malformedResponse("connection closed mid-response"))
        }
        context.fireChannelInactive()
    }
}


/// Splits a streamed (chunked) body into NDJSON lines or SSE event blocks.
private final class LineStreamHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    enum Framing { case ndjson, sse }

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let framing: Framing
    private let maximumUnitBytes: Int
    private let maximumErrorBytes: Int
    private var status = 0
    private var buffer = Data()
    private var finished = false

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation, framing: Framing,
         maximumErrorBytes: Int) {
        self.continuation = continuation; self.framing = framing
        self.maximumUnitBytes = framing == .ndjson ? 1 << 20 : 64 << 10
        self.maximumErrorBytes = maximumErrorBytes
    }

    private func finish(_ error: Error?, _ context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            status = Int(head.status.code)
        case .body(var bytes):
            buffer.append(contentsOf: bytes.readBytes(length: bytes.readableBytes) ?? [])
            guard status == 200 else {
                if buffer.count > maximumErrorBytes { finish(KoalaClientError.responseTooLarge, context) }
                return
            }
            let separator = Data(framing == .ndjson ? [0x0a] : [0x0a, 0x0a])
            while let range = buffer.range(of: separator) {
                let unit = Data(buffer[buffer.startIndex..<range.lowerBound])
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                if framing == .ndjson,
                   !((try? JSONSerialization.jsonObject(with: unit)) is [String: Any]) {
                    finish(KoalaClientError.malformedResponse("invalid log line"), context); return
                }
                continuation.yield(unit)
            }
            if buffer.count > maximumUnitBytes { finish(KoalaClientError.responseTooLarge, context) }
        case .end:
            if status == 200 {
                finish(buffer.isEmpty ? nil : KoalaClientError.malformedResponse("unterminated stream unit"), context)
            } else {
                finish(KoalaClient.apiError(KoalaHTTPResponse(status: status, headers: [:], body: buffer)), context)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(KoalaClientError.uncertain("\(error)"), context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(KoalaClientError.malformedResponse("connection closed mid-stream"), context)
        context.fireChannelInactive()
    }
}
