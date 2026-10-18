import Foundation

public enum BoundedHTTPError: Error, Equatable, Sendable {
    case tooLarge
    case noResponse
}

/// S02A2B1: response bodies read with a limit enforced while they arrive.
/// `session.data(for:)` and `session.download(for:)` read the whole body
/// before a caller can check its size; these stop at the limit, which
/// cancels the transfer.
public enum BoundedHTTP {
    /// The body of `request`, refusing more than `maximumBytes`.
    public static func data(
        _ session: URLSession, for request: URLRequest, maximumBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        let (bytes, http) = try await start(session, request, maximumBytes: Int64(maximumBytes))
        var data = Data(); data.reserveCapacity(min(maximumBytes, 64 * 1024))
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw BoundedHTTPError.tooLarge }
            data.append(byte)
        }
        return (data, http)
    }

    /// Writes the body of `request` to `output` (created owner-only),
    /// refusing more than `maximumBytes`. A refused or failed body leaves no
    /// file.
    public static func download(
        _ session: URLSession, for request: URLRequest, to output: URL, maximumBytes: Int64
    ) async throws -> HTTPURLResponse {
        let (bytes, http) = try await start(session, request, maximumBytes: maximumBytes)
        try? FileManager.default.removeItem(at: output)
        guard FileManager.default.createFile(atPath: output.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: output) } }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        var buffer = Data(); buffer.reserveCapacity(64 * 1024)
        var count: Int64 = 0
        for try await byte in bytes {
            count += 1
            guard count <= maximumBytes else { throw BoundedHTTPError.tooLarge }
            buffer.append(byte)
            if buffer.count >= 64 * 1024 { try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        try handle.synchronize()
        complete = true
        return http
    }

    private static func start(
        _ session: URLSession, _ request: URLRequest, maximumBytes: Int64
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw BoundedHTTPError.noResponse }
        // R02T: a HEAD reply has no body; its Content-Length is the resource's
        // size (a registry's answer to "does this blob exist?"). The bytes
        // that do arrive are still counted against the limit.
        if request.httpMethod?.uppercased() != "HEAD",
           let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), length > maximumBytes {
            throw BoundedHTTPError.tooLarge
        }
        return (bytes, http)
    }
}
