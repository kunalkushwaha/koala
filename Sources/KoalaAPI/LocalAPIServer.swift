import KoalaSystem
import Foundation
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix
@preconcurrency import NIOWebSocket

public final class LocalAPIServer: @unchecked Sendable {
    public static let maximumHeaderBytes = 64 * 1024
    public static let maximumControlBodyBytes = 1024 * 1024

    public let socketURL: URL
    public let expectedUID: uid_t
    public let maximumActiveConnections: Int

    private let router: APIRouter
    private let webSockets: (any LocalWebSocketAttaching)?
    private let stateLock = NSLock()
    private let admission: ConnectionAdmission
    private let upgrades = UpgradeReservations()
    /// C50 (#450): every Swift task's way back to the event loops.
    private let gate = LoopGate()
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var starting = false
    /// Set while a stop drains and shuts the loops down (#457 review, 2).
    private var stopping = false
    private var socketIdentity: (device: dev_t, inode: ino_t)?

    /// A streamed chunk that cannot be flushed within this closes the connection.
    public let streamWriteDeadline: TimeAmount

    public init(
        socketURL: URL, expectedUID: uid_t = geteuid(), maximumActiveConnections: Int = 32,
        router: APIRouter, webSockets: (any LocalWebSocketAttaching)? = nil,
        streamWriteDeadline: TimeAmount = .seconds(30)
    ) {
        self.streamWriteDeadline = streamWriteDeadline
        self.socketURL = socketURL
        self.expectedUID = expectedUID
        self.maximumActiveConnections = maximumActiveConnections
        self.router = router
        self.webSockets = webSockets
        self.admission = ConnectionAdmission(limit: maximumActiveConnections)
    }

    public func start() throws {
        stateLock.lock()
        guard channel == nil, !starting else {
            stateLock.unlock()
            throw failure("Server already running.")
        }
        // #457 review, point 2: a start during a stop's drain would reopen
        // the gate, and the stop would then close it under the new server.
        guard !stopping else {
            stateLock.unlock()
            throw failure("Server is stopping.")
        }
        starting = true
        stateLock.unlock()
        var completed = false
        defer {
            if !completed { stateLock.withLock { starting = false } }
        }
        guard maximumActiveConnections > 0 else {
            throw failure("Invalid connection budget.")
        }
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try requireOwnedDirectory(directory)
        guard chmod(directory.path, 0o700) == 0 else {
            throw posix("chmod runtime directory")
        }
        try removeOwnedStaleSocket()
        gate.reopen()

        let eventLoops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let bound = try ServerBootstrap(group: eventLoops)
                .serverChannelOption(.backlog, value: Int32(maximumActiveConnections))
                .childChannelInitializer { [self] child in configure(child) }
                .bind(unixDomainSocketPath: socketURL.path).wait()
            guard chmod(socketURL.path, 0o600) == 0 else {
                throw posix("chmod unix socket")
            }
            var information = stat()
            guard lstat(socketURL.path, &information) == 0,
                  (information.st_mode & S_IFMT) == S_IFSOCK else {
                throw posix("inspect bound unix socket")
            }
            stateLock.withLock {
                group = eventLoops
                channel = bound
                starting = false
                socketIdentity = (information.st_dev, information.st_ino)
            }
            completed = true
        } catch {
            Self.shutDown(eventLoops)
            _ = unlink(socketURL.path)
            throw error
        }
    }

    public func stop() {
        let stopped: (Channel?, MultiThreadedEventLoopGroup?, (dev_t, ino_t)?) =
            stateLock.withLock {
                let value = (channel, group, socketIdentity.map { ($0.device, $0.inode) })
                channel = nil
                group = nil
                socketIdentity = nil
                starting = false
                if value.1 != nil { stopping = true }
                return value
            }
        defer { if stopped.1 != nil { stateLock.withLock { stopping = false } } }
        if let channel = stopped.0 { try? channel.close().wait() }
        if let group = stopped.1 {
            // C50 (#450): requests still being handled get a moment to
            // answer; then whatever still waits is failed while the loops
            // run, and a task finishing later never schedules on them.
            let deadline = Date().addingTimeInterval(Self.stopDrainSeconds)
            while gate.waiting > 0, Date() < deadline { usleep(10_000) }
            gate.close()
            Self.shutDown(group)
        }
        if let identity = stopped.2 { unlinkSocket(matching: identity) }
    }

    /// `syncShutdownGracefully` completes on `DispatchQueue.global()`, which
    /// never runs when every default-QoS thread is blocked here (C02A). A
    /// private serial queue is overcommit and always gets a thread.
    private static let shutdownQueue = DispatchQueue(label: "koala.local-api.shutdown")

    /// C50: how long a stop waits for requests being handled to answer.
    static let stopDrainSeconds: TimeInterval = 2

    private static func shutDown(_ group: MultiThreadedEventLoopGroup) {
        let done = DispatchSemaphore(value: 0)
        group.shutdownGracefully(queue: shutdownQueue) { _ in done.signal() }
        done.wait()
    }

    deinit { stop() }

    private func configure(_ channel: Channel) -> EventLoopFuture<Void> {
        do {
            let uid = try channel.pipeline.syncOperations
                .withUnsafeTransportIfAvailable(of: CInt.self) { descriptor -> uid_t in
                    guard let peer = peerCredentials(descriptor) else {
                        throw POSIXError(.EPERM)
                    }
                    return peer.uid
                }
            guard let uid else { throw POSIXError(POSIXErrorCode(rawValue: ENOTSUP)!) }
            guard uid == expectedUID else {
                return configureHTTP(channel, peerUID: uid, fixedResponse: .failure(
                    status: 403, code: "UNAUTHORIZED_PEER",
                    message: "The local peer is not authorized.", retryable: false,
                    requestID: UUID().uuidString.lowercased()))
            }
            guard admission.admit(ObjectIdentifier(channel)) else {
                return configureHTTP(channel, peerUID: uid, fixedResponse: .failure(
                    status: 429, code: "RESOURCE_EXHAUSTED",
                    message: "The local API connection budget is exhausted.", retryable: true,
                    requestID: UUID().uuidString.lowercased()))
            }
            return channel.pipeline.addHandler(ConnectionReleaseHandler(
                id: ObjectIdentifier(channel), admission: admission, upgrades: upgrades))
                .flatMap {
                    guard self.upgrades.begin(channel) else {
                        return channel.eventLoop.makeFailedFuture(POSIXError(.ECONNABORTED))
                    }
                    return self.configureHTTP(channel, peerUID: uid, fixedResponse: nil)
                }
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
    }

    private func configureHTTP(
        _ channel: Channel, peerUID: uid_t, fixedResponse: APIResponse?
    ) -> EventLoopFuture<Void> {
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 256 * 1024,
            shouldUpgrade: { [self] channel, head in
                guard fixedResponse == nil, webSockets != nil else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                guard targetsAttach(head) else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                guard validUpgradeHead(head) else {
                    upgrades.reject(channel, response: .failure(
                        status: 400, code: "INVALID_ARGUMENT",
                        message: "The WebSocket upgrade is invalid.", retryable: false,
                        requestID: UUID().uuidString.lowercased()))
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                let request: APIRequest
                do {
                    request = try RequestBuilder.make(
                        head: head, body: Data(), peerUID: peerUID)
                } catch {
                    upgrades.reject(channel, response: Self.protocolResponse(error))
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                return gate.makeFutureWithTask(on: channel.eventLoop) { [self] in
                    guard let webSockets else { return nil }
                    switch await webSockets.attach(request) {
                    case .accepted(let session):
                        guard upgrades.accept(channel, session: session) else {
                            await session.detach()
                            return nil
                        }
                        return HTTPHeaders()
                    case .rejected(let response):
                        upgrades.reject(channel, response: response)
                        return nil
                    }
                }
            },
            upgradePipelineHandler: { [self] channel, _ in
                guard let session = upgrades.takeSession(channel) else {
                    return channel.eventLoop.makeFailedFuture(POSIXError(.EPROTO))
                }
                return channel.pipeline.removeHandler(name: "koala-http")
                    .flatMap {
                        channel.pipeline.addHandler(
                            WebSocketSessionHandler(session: session, gate: self.gate))
                    }
            })
        var limits = NIOHTTPDecoderLimitConfiguration()
        limits.maxHeaderFieldSize = Self.maximumHeaderBytes
        limits.maxHeaderListSize = Self.maximumHeaderBytes
        limits.maxHeaderFieldCount = 256
        return channel.pipeline.configureHTTPServerPipeline(
            withPipeliningAssistance: false,
            withServerUpgrade: ([upgrader], { _ in }),
            withErrorHandling: false,
            withDecoderLimitConfiguration: limits
        ).flatMap {
            channel.pipeline.addHandler(HTTPRequestHandler(
                router: self.router, peerUID: peerUID,
                fixedResponse: fixedResponse, upgrades: self.upgrades,
                streamWriteDeadline: self.streamWriteDeadline, gate: self.gate),
                name: "koala-http")
        }
    }

    private func validUpgradeHead(_ head: HTTPRequestHead) -> Bool {
        return head.method == .GET
            && head.version == .http1_1
            && head.headers["sec-websocket-extensions"].isEmpty
            && head.headers["sec-websocket-protocol"].isEmpty
            && validWebSocketKey(head.headers["sec-websocket-key"])
            && head.headers["sec-websocket-version"] == ["13"]
    }

    private func targetsAttach(_ head: HTTPRequestHead) -> Bool {
        let path = URLComponents(string: "http://koala.invalid\(head.uri)")?.path
        let parts = path?.split(separator: "/")
        guard let parts, parts.count == 4, parts[0] == "v1" else { return false }
        return (parts[1] == "executions" && parts[3] == "attach")
            || (parts[1] == "file-transfers" && parts[3] == "stream")
    }

    private func validWebSocketKey(_ values: [String]) -> Bool {
        guard values.count == 1,
              let bytes = Data(base64Encoded: values[0]), bytes.count == 16 else {
            return false
        }
        return true
    }

    private func removeOwnedStaleSocket() throws {
        var information = stat()
        if lstat(socketURL.path, &information) != 0 {
            if errno == ENOENT { return }
            throw posix("inspect unix socket")
        }
        guard (information.st_mode & S_IFMT) == S_IFSOCK,
              information.st_uid == geteuid() else {
            throw failure("The configured socket path is not an owned socket.")
        }
        let probe = socket(AF_UNIX, LibC.streamSocket, 0)
        guard probe >= 0 else { throw posix("probe unix socket") }
        defer { close(probe) }
        var address = try unixAddress(path: socketURL.path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                LibC.connect(
                    probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 {
            throw failure("The configured Unix socket is already active.")
        }
        let connectError = errno
        guard connectError == ECONNREFUSED || connectError == ENOENT else {
            throw failure("The configured Unix socket cannot be safely replaced.")
        }
        if connectError != ENOENT {
            unlinkSocket(matching: (information.st_dev, information.st_ino))
        }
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
            throw failure("The runtime path must be an owned directory.")
        }
    }

    private func unixAddress(path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard bytes.count <= capacity else {
            throw failure("The Unix socket path is too long.")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        setSocketAddressLength(&address)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: capacity) { target in
                for (offset, byte) in bytes.enumerated() { target[offset] = byte }
            }
        }
        return address
    }

    private func failure(_ message: String) -> APIProtocolFailure {
        APIProtocolFailure(
            status: 500, code: "INTERNAL", message: message, retryable: false)
    }

    private func posix(_ action: String) -> APIProtocolFailure {
        failure("\(action) failed (errno \(errno)).")
    }

    fileprivate static func protocolResponse(_ error: Error) -> APIResponse {
        if let failure = error as? APIProtocolFailure {
            return .failure(
                status: failure.status, code: failure.code, message: failure.message,
                retryable: failure.retryable,
                requestID: UUID().uuidString.lowercased())
        }
        return .failure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "The HTTP request is malformed.", retryable: false,
            requestID: UUID().uuidString.lowercased())
    }
}

private final class ConnectionAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var ids: Set<ObjectIdentifier> = []

    init(limit: Int) { self.limit = limit }

    func admit(_ id: ObjectIdentifier) -> Bool {
        lock.withLock {
            guard ids.count < limit else { return false }
            ids.insert(id)
            return true
        }
    }

    func release(_ id: ObjectIdentifier) {
        lock.withLock { _ = ids.remove(id) }
    }
}

private final class UpgradeReservations: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Set<ObjectIdentifier> = []
    private var earlyClosed: Set<ObjectIdentifier> = []
    private var sessions: [ObjectIdentifier: any LocalWebSocketSession] = [:]
    private var rejections: [ObjectIdentifier: APIResponse] = [:]

    func begin(_ channel: Channel) -> Bool {
        lock.withLock {
            let id = ObjectIdentifier(channel)
            guard earlyClosed.remove(id) == nil else { return false }
            open.insert(id)
            return true
        }
    }

    func accept(_ channel: Channel, session: any LocalWebSocketSession) -> Bool {
        lock.withLock {
            let id = ObjectIdentifier(channel)
            guard open.contains(id) else { return false }
            sessions[id] = session
            return true
        }
    }

    func reject(_ channel: Channel, response: APIResponse) {
        lock.withLock {
            let id = ObjectIdentifier(channel)
            guard open.contains(id) else { return }
            rejections[id] = response
        }
    }

    func takeSession(_ channel: Channel) -> (any LocalWebSocketSession)? {
        lock.withLock { sessions.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    func takeRejection(_ channel: Channel) -> APIResponse? {
        lock.withLock { rejections.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    func discard(_ channel: Channel) -> (any LocalWebSocketSession)? {
        lock.withLock {
            let id = ObjectIdentifier(channel)
            if open.remove(id) == nil { earlyClosed.insert(id) }
            rejections.removeValue(forKey: id)
            return sessions.removeValue(forKey: id)
        }
    }
}

private final class ConnectionReleaseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    private let id: ObjectIdentifier
    private let admission: ConnectionAdmission
    private let upgrades: UpgradeReservations

    init(
        id: ObjectIdentifier, admission: ConnectionAdmission,
        upgrades: UpgradeReservations
    ) {
        self.id = id
        self.admission = admission
        self.upgrades = upgrades
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func channelInactive(context: ChannelHandlerContext) {
        admission.release(id)
        if let session = upgrades.discard(context.channel) {
            Task { await session.detach() }
        }
        context.fireChannelInactive()
    }
}

private final class HTTPRequestHandler:
    ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable
{
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: APIRouter
    private let peerUID: uid_t
    private let fixedResponse: APIResponse?
    private let upgrades: UpgradeReservations
    private let streamWriteDeadline: TimeAmount
    private let gate: LoopGate
    private var head: HTTPRequestHead?
    private var body = Data()
    private var failed = false
    private var responded = false

    init(
        router: APIRouter, peerUID: uid_t, fixedResponse: APIResponse?,
        upgrades: UpgradeReservations, streamWriteDeadline: TimeAmount, gate: LoopGate
    ) {
        self.gate = gate
        self.streamWriteDeadline = streamWriteDeadline
        self.router = router
        self.peerUID = peerUID
        self.fixedResponse = fixedResponse
        self.upgrades = upgrades
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let value):
            guard head == nil else { failed = true; return }
            head = value
        case .body(var buffer):
            guard !failed,
                  body.count + buffer.readableBytes
                    <= LocalAPIServer.maximumControlBodyBytes else {
                failed = true
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            respond(context)
        }
    }

    private func respond(_ context: ChannelHandlerContext) {
        guard !responded else { return }
        responded = true
        let response: EventLoopFuture<APIResponse>
        if let fixedResponse {
            response = context.eventLoop.makeSucceededFuture(fixedResponse)
        } else if failed || head == nil {
            response = context.eventLoop.makeSucceededFuture(.failure(
                status: failed ? 413 : 400,
                code: failed ? "PAYLOAD_TOO_LARGE" : "INVALID_ARGUMENT",
                message: failed
                    ? "The control request body exceeds 1 MiB."
                    : "The HTTP request is malformed.",
                retryable: false, requestID: UUID().uuidString.lowercased()))
        } else if let rejected = upgrades.takeRejection(context.channel) {
            response = context.eventLoop.makeSucceededFuture(rejected)
        } else {
            let current = head!
            let bytes = body
            response = gate.makeFutureWithTask(on: context.eventLoop) { [router, peerUID] in
                do {
                    return await router.route(try RequestBuilder.make(
                        head: current, body: bytes, peerUID: peerUID))
                } catch {
                    return LocalAPIServer.protocolResponse(error)
                }
            }
        }
        let eventContext = EventLoopContext(context)
        response.whenComplete { [weak self, eventContext] result in
            guard let self else { return }
            let value = (try? result.get()) ?? .failure(
                status: 500, code: "INTERNAL",
                message: "The request could not be completed.", retryable: false,
                requestID: UUID().uuidString.lowercased())
            self.write(value, context: eventContext.value)
        }
    }

    private func write(_ response: APIResponse, context: ChannelHandlerContext) {
        if let stream = response.stream {
            writeStream(response, stream: stream, context: context)
            return
        }
        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            headers.add(name: name, value: value)
        }
        headers.replaceOrAdd(
            name: "content-length", value: String(response.body.count))
        headers.replaceOrAdd(name: "connection", value: "close")
        context.write(wrapOutboundOut(.head(.init(
            version: .http1_1,
            status: HTTPResponseStatus(statusCode: response.status),
            headers: headers))), promise: nil)
        if !response.body.isEmpty {
            var buffer = context.channel.allocator.buffer(
                capacity: response.body.count)
            buffer.writeBytes(response.body)
            context.write(
                wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        let eventContext = EventLoopContext(context)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete {
            [eventContext] _ in
            eventContext.value.close(promise: nil)
        }
    }

    /// Chunked body with backpressure: each chunk is flushed before the next
    /// is requested. A flush that does not finish within the write deadline
    /// closes the connection.
    private func writeStream(_ response: APIResponse, stream: any APIResponseStream,
                             context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        for (name, value) in response.headers { headers.add(name: name, value: value) }
        headers.remove(name: "content-length")
        headers.replaceOrAdd(name: "transfer-encoding", value: "chunked")
        headers.replaceOrAdd(name: "connection", value: "close")
        context.writeAndFlush(wrapOutboundOut(.head(.init(
            version: .http1_1, status: HTTPResponseStatus(statusCode: response.status),
            headers: headers))), promise: nil)
        let eventContext = EventLoopContext(context)
        let channel = context.channel
        let deadline = streamWriteDeadline
        let handler = HTTPStreamWriter(handler: self)
        let gate = self.gate
        Task {
            // C50 (#450): every step back onto the loop goes through the
            // gate; once the server is stopping, the stream just ends.
            var finished = false
            do {
                while channel.isActive, let chunk = try await stream.next() {
                    guard !chunk.isEmpty else { continue }
                    guard let (flushed, timeout) = gate.whileOpen({ () -> (EventLoopFuture<Void>, Scheduled<Void>) in
                        let flushed = channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
                            var buffer = channel.allocator.buffer(capacity: chunk.count)
                            buffer.writeBytes(chunk)
                            return eventContext.value.writeAndFlush(
                                handler.wrap(.body(.byteBuffer(buffer))))
                        }
                        let timeout = channel.eventLoop.scheduleTask(in: deadline) {
                            channel.close(promise: nil)
                        }
                        return (flushed, timeout)
                    }) else { break }
                    defer { _ = gate.whileOpen { timeout.cancel() } }
                    try await gate.wait(flushed)
                }
                finished = channel.isActive
            } catch {}
            if finished, let ended = gate.whileOpen({
                channel.eventLoop.flatSubmit {
                    eventContext.value.writeAndFlush(handler.wrap(.end(nil)))
                }
            }) {
                _ = try? await gate.wait(ended)
            } else {
                await stream.cancel()
            }
            _ = gate.whileOpen { channel.close(promise: nil) }
        }
    }

    fileprivate func wrapResponsePart(_ part: HTTPServerResponsePart) -> NIOAny {
        wrapOutboundOut(part)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if let upgrade = error as? NIOWebSocketUpgradeError,
           upgrade == .unsupportedWebSocketTarget {
            return
        }
        if let upgrade = error as? NIOWebSocketUpgradeError,
           upgrade == .invalidUpgradeHeader, !responded {
            responded = true
            write(.failure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "The WebSocket upgrade is invalid.", retryable: false,
                requestID: UUID().uuidString.lowercased()), context: context)
            return
        }
        context.close(promise: nil)
    }
}

/// Lets the streaming task wrap response parts without capturing the
/// non-Sendable handler type directly.
private struct HTTPStreamWriter: @unchecked Sendable {
    let handler: HTTPRequestHandler
    func wrap(_ part: HTTPServerResponsePart) -> NIOAny { handler.wrapResponsePart(part) }
}

private enum RequestBuilder {
    static func make(
        head: HTTPRequestHead, body: Data, peerUID: uid_t
    ) throws -> APIRequest {
        guard [HTTPMethod.GET, .POST, .PUT, .DELETE].contains(head.method),
              head.version == .http1_1, head.uri.first == "/",
              !head.uri.contains("#") else { throw malformed() }
        var headers: [String: String] = [:]
        for (name, value) in head.headers {
            let key = name.lowercased()
            guard headers[key] == nil else { throw malformed() }
            headers[key] = value
        }
        guard headers["transfer-encoding"] == nil else {
            throw APIProtocolFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "Transfer-Encoding is not supported.", retryable: false)
        }
        if let encoding = headers["content-encoding"],
           encoding.lowercased() != "identity" {
            throw APIProtocolFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "Content compression is not supported.", retryable: false)
        }
        guard body.count <= LocalAPIServer.maximumControlBodyBytes else {
            throw APIProtocolFailure(
                status: 413, code: "PAYLOAD_TOO_LARGE",
                message: "The control request body exceeds 1 MiB.", retryable: false)
        }
        let components = URLComponents(
            string: "http://koala.invalid\(head.uri)")
        guard let path = components?.url?.path else { throw malformed() }
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            guard query[item.name] == nil else { throw malformed() }
            query[item.name] = item.value ?? ""
        }
        return APIRequest(
            method: head.method.rawValue, path: path, query: query,
            headers: headers, body: body, peerUID: UInt32(peerUID))
    }

    private static func malformed() -> APIProtocolFailure {
        APIProtocolFailure(
            status: 400, code: "INVALID_ARGUMENT",
            message: "The HTTP request is malformed.", retryable: false)
    }
}

private final class WebSocketSessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let session: any LocalWebSocketSession
    private var detached = false
    private var pollTask: RepeatedTask?
    private var pollInFlight = false
    private var pendingOperations = 0
    private var unwritableSince: NIODeadline?
    private var closing = false
    /// Client messages are delivered to the session one at a time, in
    /// arrival order; stdin bytes and transfer frames are order-sensitive.
    private var receiveTail: EventLoopFuture<Void>?
    private var readingPaused = false
    private static let pendingLimit = 16
    /// Frames already decoded when reading pauses may still arrive.
    private static let pausedPendingLimit = 64

    private let gate: LoopGate

    init(session: any LocalWebSocketSession, gate: LoopGate) {
        self.session = session; self.gate = gate
    }

    func handlerAdded(context: ChannelHandlerContext) {
        run(context) { try await self.session.attached() }
        let eventContext = EventLoopContext(context)
        pollTask = context.eventLoop.scheduleRepeatedTask(
            initialDelay: .milliseconds(20), delay: .milliseconds(20)
        ) { [weak self, eventContext] _ in
            let context = eventContext.value
            guard let self, context.channel.isActive else { return }
            guard context.channel.isWritable else {
                if let since = self.unwritableSince {
                    if NIODeadline.now() - since >= .seconds(5) {
                        self.close(context, code: .policyViolation, force: true)
                    }
                } else {
                    self.unwritableSince = .now()
                }
                return
            }
            self.unwritableSince = nil
            guard !self.pollInFlight else { return }
            self.pollInFlight = true
            self.runMany(context, completion: { self.pollInFlight = false }) {
                try await self.session.poll()
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closing else { return }
        let frame = unwrapInboundIn(data)
        guard frame.maskKey != nil, frame.fin,
              !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
            close(context, code: .protocolError)
            return
        }
        switch frame.opcode {
        case .binary:
            let bytes = Data(buffer: frame.unmaskedData)
            guard bytes.count <= session.maximumBinaryFrameBytes else {
                close(context, code: .messageTooLarge)
                return
            }
            runReceive(context, .binary(bytes))
        case .text:
            let bytes = Data(buffer: frame.unmaskedData)
            guard bytes.count <= 256 << 10,
                  String(data: bytes, encoding: .utf8) != nil else {
                close(context, code: .dataInconsistentWithMessage)
                return
            }
            runReceive(context, .text(bytes))
        case .ping:
            let payload = frame.unmaskedData
            guard payload.readableBytes <= 125 else {
                close(context, code: .protocolError)
                return
            }
            context.writeAndFlush(wrapOutboundOut(.init(
                fin: true, opcode: .pong, data: payload)), promise: nil)
        case .pong:
            break
        case .connectionClose:
            let payload = frame.unmaskedData
            guard Self.validClosePayload(payload) else {
                close(context, code: .protocolError)
                return
            }
            closing = true
            context.writeAndFlush(wrapOutboundOut(.init(
                fin: true, opcode: .connectionClose, data: payload)))
                .whenComplete { [eventContext = EventLoopContext(context)] _ in
                    eventContext.value.close(promise: nil)
                }
        default:
            close(context, code: .protocolError)
        }
    }

    private func run(
        _ context: ChannelHandlerContext,
        operation: @escaping @Sendable () async throws -> LocalWebSocketOutbound
    ) {
        let eventContext = EventLoopContext(context)
        gate.makeFutureWithTask(on: context.eventLoop, operation).whenComplete {
            [weak self, eventContext] result in
            guard let self else { return }
            let context = eventContext.value
            switch result {
            case .success(let output):
                self.write(output, context: context)
                context.flush()
            case .failure:
                self.close(context, code: .unexpectedServerError)
            }
        }
    }

    private func runReceive(_ context: ChannelHandlerContext, _ message: LocalWebSocketInbound) {
        let loop = context.eventLoop
        let session = self.session
        let gate = self.gate
        let previous = receiveTail ?? loop.makeSucceededVoidFuture()
        var started: EventLoopFuture<[LocalWebSocketOutbound]>!
        runMany(context, start: { operation in
            started = previous.flatMap { gate.makeFutureWithTask(on: loop, operation) }
            return started
        }) {
            try await session.receive(message)
        }
        if let started { receiveTail = started.map { _ in () }.recover { _ in () } }
    }

    private func runMany(
        _ context: ChannelHandlerContext,
        completion: @escaping @Sendable () -> Void = {},
        start: ((@escaping @Sendable () async throws -> [LocalWebSocketOutbound])
            -> EventLoopFuture<[LocalWebSocketOutbound]>)? = nil,
        operation: @escaping @Sendable () async throws -> [LocalWebSocketOutbound]
    ) {
        let pauses = session.pausesReadingWhenBusy
        guard pendingOperations < (pauses ? Self.pausedPendingLimit : Self.pendingLimit) else {
            close(context, code: .policyViolation)
            return
        }
        pendingOperations += 1
        if pauses, !readingPaused, pendingOperations >= Self.pendingLimit {
            readingPaused = true
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in }
        }
        let eventContext = EventLoopContext(context)
        let future = start?(operation) ?? gate.makeFutureWithTask(on: context.eventLoop, operation)
        future.whenComplete {
            [weak self, eventContext] result in
            guard let self else { return }
            let context = eventContext.value
            self.pendingOperations -= 1
            if self.readingPaused, self.pendingOperations < Self.pendingLimit / 2 {
                self.readingPaused = false
                context.channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in }
                context.read()
            }
            completion()
            switch result {
            case .success(let outputs):
                outputs.forEach { self.write($0, context: context) }
                context.flush()
            case .failure(let error):
                self.close(context, code: error is LocalWebSocketSessionFinished
                    ? .normalClosure : .unexpectedServerError)
            }
        }
    }

    private func write(
        _ output: LocalWebSocketOutbound, context: ChannelHandlerContext
    ) {
        let opcode: WebSocketOpcode
        let data: Data
        switch output {
        case .binary(let value): opcode = .binary; data = value
        case .text(let value): opcode = .text; data = value
        }
        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        context.write(wrapOutboundOut(.init(
            fin: true, opcode: opcode, data: buffer)), promise: nil)
    }

    private func close(
        _ context: ChannelHandlerContext, code: WebSocketErrorCode,
        force: Bool = false
    ) {
        guard !closing else { return }
        closing = true
        var buffer = context.channel.allocator.buffer(capacity: 2)
        buffer.write(webSocketErrorCode: code)
        let frame = wrapOutboundOut(WebSocketFrame(
            fin: true, opcode: .connectionClose, data: buffer))
        if force {
            context.writeAndFlush(frame, promise: nil)
            context.close(promise: nil)
        } else {
            let eventContext = EventLoopContext(context)
            context.writeAndFlush(frame)
                .whenComplete { [eventContext] _ in
                    eventContext.value.close(promise: nil)
                }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        detach()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) { detach() }

    private func detach() {
        guard !detached else { return }
        detached = true
        pollTask?.cancel()
        Task { await session.detach() }
    }

    private static func validClosePayload(_ payload: ByteBuffer) -> Bool {
        if payload.readableBytes == 0 { return true }
        guard payload.readableBytes >= 2,
              let code: UInt16 = payload.getInteger(at: payload.readerIndex),
              (code == 1000 || (1001...1003).contains(code)
                || (1007...1011).contains(code) || (3000...4999).contains(code)) else {
            return false
        }
        let reasonStart = payload.readerIndex + 2
        let reason = payload.getBytes(
            at: reasonStart, length: payload.writerIndex - reasonStart) ?? []
        return String(bytes: reason, encoding: .utf8) != nil
    }
}

// NIO invokes these captures only on the context's event loop. The wrapper
// records that confinement for Swift's sendability checker without exposing
// the context outside this transport implementation.
private struct EventLoopContext: @unchecked Sendable {
    let value: ChannelHandlerContext
    init(_ value: ChannelHandlerContext) { self.value = value }
}

private extension Data {
    init(buffer: ByteBuffer) {
        var copy = buffer
        self.init(copy.readBytes(length: copy.readableBytes) ?? [])
    }
}
