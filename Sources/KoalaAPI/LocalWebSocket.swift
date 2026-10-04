import Foundation

public enum LocalWebSocketInbound: Sendable, Equatable {
    case binary(Data)
    case text(Data)
}

public enum LocalWebSocketOutbound: Sendable, Equatable {
    case binary(Data)
    case text(Data)
}

public protocol LocalWebSocketSession: Sendable {
    /// The largest client binary frame the session accepts.
    var maximumBinaryFrameBytes: Int { get }
    /// When true, the server stops reading the socket while 16 client
    /// operations are pending instead of closing the stream (1008).
    var pausesReadingWhenBusy: Bool { get }
    func attached() async throws -> LocalWebSocketOutbound
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound]
    func poll() async throws -> [LocalWebSocketOutbound]
    func detach() async
}

extension LocalWebSocketSession {
    /// The execution stream's limit: one channel byte plus 64 KiB.
    public var maximumBinaryFrameBytes: Int { (64 << 10) + 1 }
    public var pausesReadingWhenBusy: Bool { false }
}

/// Thrown by a session after its final frames to close normally (1000).
public struct LocalWebSocketSessionFinished: Error, Sendable {
    public init() {}
}

/// Routes WebSocket attaches to the attacher registered for a path prefix
/// (the first two path segments, for example `v1/executions`).
public struct RoutingWebSocketAttacher: LocalWebSocketAttaching {
    private let routes: [String: any LocalWebSocketAttaching]

    public init(_ routes: [String: any LocalWebSocketAttaching]) { self.routes = routes }

    public func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        let parts = request.path.split(separator: "/").prefix(2).joined(separator: "/")
        guard let attacher = routes[parts] else {
            return .rejected(.failure(
                status: 404, code: "NOT_FOUND", message: "No stream is served at this path.",
                retryable: false, requestID: request.requestID))
        }
        return await attacher.attach(request)
    }
}

public enum LocalWebSocketAttachResult: Sendable {
    case accepted(any LocalWebSocketSession)
    case rejected(APIResponse)
}

public protocol LocalWebSocketAttaching: Sendable {
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult
}
