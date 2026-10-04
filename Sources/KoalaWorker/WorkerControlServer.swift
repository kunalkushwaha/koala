import Darwin
import Foundation
import KoalaAPI

public actor WorkerControlEndpoint {
    private let worker: ProductionVZWorker
    private let authenticator: ReconnectAuthenticator

    public init(worker: ProductionVZWorker, authenticator: ReconnectAuthenticator) {
        self.worker = worker; self.authenticator = authenticator
    }

    public func handle(_ data: Data) async throws -> Data {
        guard data.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let canonical: Data
        do {
            canonical = try StrictJSON.canonicalObject(
                data, allowedTopLevelKeys: [
                    "schemaVersion", "type", "operation", "runId", "nonce", "proof",
                ])
        } catch { throw WorkerError.authenticationFailed }
        let request: WorkerControlRequest
        do { request = try JSONDecoder().decode(WorkerControlRequest.self, from: canonical) }
        catch { throw WorkerError.authenticationFailed }
        try authenticator.authenticate(request)
        if request.operation == "stop" { _ = await worker.stop(force: false) }
        let observation = await worker.observation()
        let phase: WorkerControlPhase = switch observation.phase {
        case .starting: .starting
        case .ready: .ready
        case .degraded, .terminationUnknown: .degraded
        case .stopping: .stopping
        case .stopped: .stopped
        }
        let response = WorkerControlResponse(
            runId: observation.runId, workerInstanceId: observation.workerInstanceId,
            nonce: request.nonce,
            proof: authenticator.responseProof(
                nonce: request.nonce,
                workerInstanceID: observation.workerInstanceId,
                phase: phase,
                lastJournalSequence: observation.lastJournalSequence,
                helperStatus: observation.helperStatus),
            phase: phase, lastJournalSequence: observation.lastJournalSequence,
            helperStatus: observation.helperStatus)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(response)
    }
}

public final class WorkerControlServer: @unchecked Sendable {
    private let listener: Int32
    private let expectedUID: uid_t
    private let endpoint: WorkerControlEndpoint

    public init(
        inheritedListener: Int32, expectedUID: uid_t = geteuid(),
        endpoint: WorkerControlEndpoint
    ) throws {
        guard inheritedListener >= 3 else { throw WorkerError.invalidBootstrap("control listener") }
        var socketType: Int32 = 0
        var typeLength = socklen_t(MemoryLayout.size(ofValue: socketType))
        guard getsockopt(inheritedListener, SOL_SOCKET, SO_TYPE, &socketType, &typeLength) == 0,
              socketType == SOCK_STREAM else {
            throw WorkerError.invalidBootstrap("control listener is not a stream socket")
        }
        self.listener = inheritedListener; self.expectedUID = expectedUID
        self.endpoint = endpoint
    }

    public func serveOne() async throws {
        let connection = try await Self.acceptOwner(
            listener: listener, expectedUID: expectedUID)
        defer { close(connection) }
        let body = try Self.readFrame(connection)
        let response = try await endpoint.handle(body)
        try Self.writeFrame(response, to: connection)
    }

    public static func makeOwnerOnlyListener(at url: URL) throws -> Int32 {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var directoryStat = stat()
        guard lstat(directory.path, &directoryStat) == 0,
              (directoryStat.st_mode & S_IFMT) == S_IFDIR,
              directoryStat.st_uid == geteuid(), chmod(directory.path, 0o700) == 0 else {
            throw WorkerError.invalidPlan("unsafe control socket directory")
        }
        var socketStat = stat()
        errno = 0
        if lstat(url.path, &socketStat) == 0 {
            throw WorkerError.invalidPlan("control socket path already exists")
        }
        guard errno == ENOENT else {
            throw WorkerError.backend("inspect control socket path: errno \(errno)")
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posix("create control socket") }
        do {
            var noSignal: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                             socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else {
                throw posix("configure control socket")
            }
            var address = try unixAddress(url.path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw posix("bind control socket") }
            guard chmod(url.path, 0o600) == 0 else {
                throw posix("set control socket mode")
            }
            guard listen(descriptor, 4) == 0 else {
                throw posix("listen on control socket")
            }
            return descriptor
        } catch {
            close(descriptor); unlink(url.path); throw error
        }
    }

    public static func connect(to url: URL, receiveTimeoutSeconds: Int = 5) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posix("create control client") }
        do {
            var noSignal: Int32 = 1
            var timeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                             socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
                  setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                  setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
                throw posix("configure control client")
            }
            var address = try unixAddress(url.path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw posix("connect control client") }
            return descriptor
        } catch { close(descriptor); throw error }
    }

    public static func exchange(_ request: Data, on descriptor: Int32) throws -> Data {
        try writeFrame(request, to: descriptor); return try readFrame(descriptor)
    }

    static func acceptOwner(listener: Int32, expectedUID: uid_t) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let connection = Darwin.accept(listener, nil, nil)
                    guard connection >= 0 else { throw Self.posix("accept owner connection") }
                    var peerUID: uid_t = 0; var peerGID: gid_t = 0
                    guard getpeereid(connection, &peerUID, &peerGID) == 0,
                          peerUID == expectedUID else {
                        close(connection); throw WorkerError.authenticationFailed
                    }
                    // Set explicitly rather than relying on inheritance from the
                    // listener: a write to a departed peer must fail, not kill the worker.
                    var noSignal: Int32 = 1
                    var timeout = timeval(tv_sec: 5, tv_usec: 0)
                    guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                                     socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
                          setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                     socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                          setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                                     socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
                        close(connection); throw Self.posix("configure owner timeout")
                    }
                    continuation.resume(returning: connection)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    public static func readFrame(_ descriptor: Int32) throws -> Data {
        let header = try readExactly(4, from: descriptor)
        let count = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard count > 0, count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        return try readExactly(Int(count), from: descriptor)
    }

    public static func writeFrame(_ data: Data, to descriptor: Int32) throws {
        guard !data.isEmpty, data.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let count = UInt32(data.count)
        var framed = Data([
            UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
            UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count),
        ]); framed.append(data)
        try framed.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(
                    descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posix("write control frame")
                }
                offset += written
            }
        }
    }

    private static func readExactly(_ count: Int, from descriptor: Int32) throws -> Data {
        var data = Data(count: count); var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < count {
                let received = Darwin.read(
                    descriptor, raw.baseAddress!.advanced(by: offset), count - offset)
                if received < 0 {
                    if errno == EINTR { continue }
                    throw posix("read control frame")
                }
                guard received > 0 else { throw WorkerError.authenticationFailed }
                offset += received
            }
        }
        return data
    }

    private static func unixAddress(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else {
            throw WorkerError.invalidPlan("control socket path length")
        }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: capacity) { target in
                target.initialize(repeating: 0, count: capacity)
                for (index, byte) in bytes.enumerated() { target[index] = byte }
            }
        }
        return address
    }

    private static func posix(_ operation: String) -> WorkerError {
        .backend("\(operation): errno \(errno)")
    }
}
