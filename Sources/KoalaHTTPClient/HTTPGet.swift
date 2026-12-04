#if !canImport(Darwin)
import Foundation
import NIOCore

/// C66: one bounded GET for an async caller on Linux (`koala template
/// update`), on an `HTTPExchange`: the trust checked in the handshake,
/// HTTPS through the environment's proxy, redirects never followed. The
/// exchange blocks its thread, so it runs on a dispatch queue, off the
/// cooperative pool; cancelling the caller's task ends it at once.
public enum HTTPGet {
    public enum Result: Equatable, Sendable {
        /// A 200, with its body.
        case ok(Data)
        /// Any other final status; its body is not read.
        case status(Int)
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The body (or its declared `Content-Length`) is over the limit.
        case tooLarge
    }

    /// GETs `url`. `trust` is nil only for plain http, which
    /// `allowPlainHTTP` must permit. `timeout` (seconds) bounds the whole
    /// request: connecting, the head and the body. Throws
    /// `HTTPExchange.Failure`, `Failure.tooLarge`, or `CancellationError`.
    public static func fetch(_ url: URL, maximumBytes: Int, trust: HTTPClientTrust?,
                             allowPlainHTTP: Bool, timeout: Double) async throws -> Result {
        let exchange = HTTPExchange()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Swift.Result {
                        try run(exchange, url, maximumBytes: maximumBytes, trust: trust,
                                allowPlainHTTP: allowPlainHTTP, timeout: timeout)
                    })
                }
            }
        } onCancel: {
            exchange.cancel()
        }
    }

    private static func run(_ exchange: HTTPExchange, _ url: URL, maximumBytes: Int, trust: HTTPClientTrust?,
                            allowPlainHTTP: Bool, timeout: Double) throws -> Result {
        defer { exchange.close() }
        let deadline = Date().addingTimeInterval(timeout)
        func remaining() throws -> Double {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw HTTPExchange.Failure.timeout }
            return left
        }
        do {
            let connect = Int64(max(1, min(try remaining(), 30)) * 1000)
            try exchange.start(method: "GET", url: url, headers: [("Accept", "*/*")], body: [],
                               trust: trust, allowPlainHTTP: allowPlainHTTP, connectTimeout: .milliseconds(connect))
            var body = Data()
            while true {
                switch try exchange.next(timeout: try remaining()) {
                case .head(let status, let headers):
                    guard status == 200 else { return .status(status) }
                    if let length = headers.first(where: { $0.0.lowercased() == "content-length" }).flatMap({ Int($0.1) }),
                       length > maximumBytes {
                        throw Failure.tooLarge
                    }
                case .body(let bytes):
                    guard body.count + bytes.count <= maximumBytes else { throw Failure.tooLarge }
                    body.append(contentsOf: bytes)
                case .end:
                    return .ok(body)
                }
            }
        } catch HTTPExchange.Failure.cancelled {
            throw CancellationError()
        }
    }
}
#endif
