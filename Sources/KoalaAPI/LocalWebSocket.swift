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
    func attached() async throws -> LocalWebSocketOutbound
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound]
    func poll() async throws -> [LocalWebSocketOutbound]
    func detach() async
}

public enum LocalWebSocketAttachResult: Sendable {
    case accepted(any LocalWebSocketSession)
    case rejected(APIResponse)
}

public protocol LocalWebSocketAttaching: Sendable {
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult
}
