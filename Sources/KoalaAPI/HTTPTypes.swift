import KoalaSystem
import Foundation

public enum JSONValue: Codable, Equatable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    static func parse(_ text: String?) -> JSONValue? {
        guard let text else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}

public struct APIRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    public let headers: [String: String]
    public let body: Data
    public let requestID: String
    public let pathParameters: [String: String]
    public let peerUID: UInt32

    public init(
        method: String, path: String, query: [String: String] = [:],
        headers: [String: String] = [:], body: Data = Data(),
        requestID: String = UUID().uuidString.lowercased(),
        pathParameters: [String: String] = [:], peerUID: UInt32 = UInt32(geteuid())
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.requestID = requestID
        self.pathParameters = pathParameters
        self.peerUID = peerUID
    }

    func replacing(body: Data? = nil, pathParameters: [String: String]? = nil) -> APIRequest {
        APIRequest(
            method: method, path: path, query: query, headers: headers,
            body: body ?? self.body, requestID: requestID,
            pathParameters: pathParameters ?? self.pathParameters, peerUID: peerUID)
    }
}

/// A streamed response body (W08B1). The server asks for the next chunk only
/// after the previous one was flushed to the socket, so a slow reader holds
/// at most one chunk here plus the kernel socket buffer.
public protocol APIResponseStream: Sendable {
    /// The next chunk, or nil when the body is complete.
    func next() async throws -> Data?
    /// The peer went away or the write deadline passed.
    func cancel() async
}

public struct APIResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data
    /// When set, `body` is ignored and the chunks are sent with chunked
    /// transfer encoding.
    public let stream: (any APIResponseStream)?

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(),
                stream: (any APIResponseStream)? = nil) {
        self.status = status
        self.headers = headers
        self.body = body
        self.stream = stream
    }

    public static func json<T: Encodable>(
        status: Int, _ value: T, headers: [String: String] = [:]
    ) -> APIResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            var outputHeaders = headers
            outputHeaders["Content-Type"] = "application/json"
            return APIResponse(status: status, headers: outputHeaders, body: try encoder.encode(value))
        } catch {
            return failure(
                status: 500, code: "INTERNAL", message: "The response could not be encoded.",
                retryable: false, requestID: UUID().uuidString.lowercased())
        }
    }

    public static func jsonObject(
        status: Int, _ value: [String: Any], headers: [String: String] = [:]
    ) -> APIResponse {
        do {
            let body = try JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
            var outputHeaders = headers
            outputHeaders["Content-Type"] = "application/json"
            return APIResponse(status: status, headers: outputHeaders, body: body)
        } catch {
            return failure(
                status: 500, code: "INTERNAL", message: "The response could not be encoded.",
                retryable: false, requestID: UUID().uuidString.lowercased())
        }
    }

    public static func failure(
        status: Int, code: String, message: String, retryable: Bool,
        requestID: String, details: [String: String] = [:]
    ) -> APIResponse {
        var error: [String: Any] = [
            "code": code, "message": message, "retryable": retryable,
            "requestId": requestID,
        ]
        if !details.isEmpty { error["details"] = details }
        return jsonObject(status: status, ["error": error])
    }
}

struct APIProtocolFailure: Error {
    let status: Int
    let code: String
    let message: String
    let retryable: Bool
}
