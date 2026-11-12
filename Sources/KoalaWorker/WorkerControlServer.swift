import KoalaSystem
import Foundation
import KoalaAPI

public actor WorkerControlEndpoint {
    private let worker: ProductionVZWorker
    private let authenticator: ReconnectAuthenticator

    public init(worker: ProductionVZWorker, authenticator: ReconnectAuthenticator) {
        self.worker = worker; self.authenticator = authenticator
    }

    /// `descriptors` arrived with the request (SCM_RIGHTS); the caller closes
    /// them. Only an authenticated `network-reattach` may carry one (C09F1).
    public func handle(_ data: Data, descriptors: [Int32] = []) async throws -> Data {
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
        if request.operation == "network-reattach" {
            guard descriptors.count == 1, Self.isDatagramUnixSocket(descriptors[0]) else {
                throw WorkerError.authenticationFailed
            }
            let kept = fcntl(descriptors[0], F_DUPFD_CLOEXEC, 3)
            guard kept >= 0 else { throw WorkerError.backend("network reattach: dup") }
            try await worker.reattachNetwork(descriptor: kept)
        } else if !descriptors.isEmpty {
            throw WorkerError.authenticationFailed
        }
        if request.operation == "stop" { _ = await worker.stop(force: false) }
        let observation = await worker.observation()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if request.operation == "statistics" {
            // W17B: the serve loop ends the worker on any error that isn't a
            // WorkerError, so nothing else may leave here.
            let guest = await worker.guestStatistics()
            let response = WorkerStatisticsResponse(
                runId: observation.runId, workerInstanceId: observation.workerInstanceId, nonce: request.nonce,
                guest: guest, proof: authenticator.statisticsProof(
                    nonce: request.nonce, workerInstanceID: observation.workerInstanceId, guest: guest))
            do { return try encoder.encode(response) } catch { throw WorkerError.backend("statistics encoding") }
        }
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
        return try encoder.encode(response)
    }

    static func isDatagramUnixSocket(_ descriptor: Int32) -> Bool {
        var status = stat()
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        var address = sockaddr_storage()
        var addressLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return fstat(descriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK
            && getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &length) == 0 && type == LibC.datagramSocket
            && withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &addressLength) }
            } == 0 && Int32(address.ss_family) == AF_UNIX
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
              socketType == LibC.streamSocket else {
            throw WorkerError.invalidBootstrap("control listener is not a stream socket")
        }
        self.listener = inheritedListener; self.expectedUID = expectedUID
        self.endpoint = endpoint
    }

    public func serveOne() async throws {
        let connection = try await Self.acceptOwner(
            listener: listener, expectedUID: expectedUID)
        defer { close(connection) }
        let (body, descriptors) = try Self.readFrameAndDescriptors(connection)
        defer { descriptors.forEach { close($0) } }
        let response = try await endpoint.handle(body, descriptors: descriptors)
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
        let descriptor = socket(AF_UNIX, LibC.streamSocket, 0)
        guard descriptor >= 0 else { throw posix("create control socket") }
        do {
            guard setNoSigPipe(descriptor) == 0 else {
                throw posix("configure control socket")
            }
            var address = try unixAddress(url.path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    LibC.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw posix("bind control socket") }
            guard chmod(url.path, 0o600) == 0 else {
                throw posix("set control socket mode")
            }
            // C45 (#441): macOS refuses a connect to a full backlog at once
            // (ECONNREFUSED); with a backlog of 4, execs sent 8 at once failed.
            guard listen(descriptor, SOMAXCONN) == 0 else {
                throw posix("listen on control socket")
            }
            return descriptor
        } catch {
            close(descriptor); unlink(url.path); throw error
        }
    }

    /// C45 (#441): a connect refused or timed out before the worker accepted
    /// it sent nothing, so it is retried, within about a second in all.
    /// C55: tests pass a longer `retryMilliseconds` where a slow host must not
    /// decide the result.
    public static func connect(to url: URL, receiveTimeoutSeconds: Int = 5,
                               retryMilliseconds: Int = connectRetryMilliseconds) throws -> Int32 {
        let deadline = DispatchTime.now() + .milliseconds(retryMilliseconds)
        var attempt = 0
        while true {
            do { return try connectOnce(to: url, receiveTimeoutSeconds: receiveTimeoutSeconds) }
            catch ConnectFailure.notAccepted(let error) {
                attempt += 1
                guard DispatchTime.now() < deadline else { throw error }
                usleep(useconds_t(min(attempt, 8) * 25_000))
            }
        }
    }

    public static let connectRetryMilliseconds = 1_000

    private enum ConnectFailure: Error { case notAccepted(WorkerError) }

    private static func connectOnce(to url: URL, receiveTimeoutSeconds: Int) throws -> Int32 {
        let descriptor = socket(AF_UNIX, LibC.streamSocket, 0)
        guard descriptor >= 0 else { throw posix("create control client") }
        do {
            var timeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
            guard setNoSigPipe(descriptor) == 0,
                  setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                  setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
                throw posix("configure control client")
            }
            var address = try unixAddress(url.path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    LibC.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else {
                let code = errno
                let failure = WorkerError.backend("connect control client: errno \(code)")
                if [ECONNREFUSED, EAGAIN, EWOULDBLOCK].contains(code) {
                    throw ConnectFailure.notAccepted(failure)
                }
                throw failure
            }
            return descriptor
        } catch { close(descriptor); throw error }
    }

    public static func exchange(_ request: Data, on descriptor: Int32) throws -> Data {
        try writeFrame(request, to: descriptor); return try readFrame(descriptor)
    }

    /// C09F1: the request's header carries `passing` (SCM_RIGHTS).
    public static func exchange(_ request: Data, on descriptor: Int32, passing: Int32) throws -> Data {
        guard !request.isEmpty, request.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let count = UInt32(request.count)
        var header: [UInt8] = [UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                               UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)]
        let space = cmsgSpace(MemoryLayout<Int32>.size)
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
        defer { control.deallocate() }
        memset(control, 0, space)
        let sent = header.withUnsafeMutableBytes { raw -> Int in
            var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
            var message = msghdr()
            message.msg_iov = withUnsafeMutablePointer(to: &vector) { $0 }
            message.msg_iovlen = 1
            message.msg_control = control
            message.msg_controllen = .init(space)
            let cmsg = control.assumingMemoryBound(to: cmsghdr.self)
            cmsg.pointee.cmsg_len = .init(cmsgLength(MemoryLayout<Int32>.size))
            cmsg.pointee.cmsg_level = SOL_SOCKET
            cmsg.pointee.cmsg_type = Int32(SCM_RIGHTS)
            control.advanced(by: cmsgLength(0)).storeBytes(of: passing, as: Int32.self)
            return withUnsafePointer(to: &message) { sendmsg(descriptor, $0, sendNoSignalFlags) }
        }
        guard sent == header.count else { throw posix("send control frame descriptor") }
        try writeAll(request, to: descriptor)
        return try readFrame(descriptor)
    }

    /// Reads a frame and any descriptors passed with its header. Only the
    /// `msg_controllen` bytes the kernel wrote are parsed (as B01A2's broker
    /// wire does); every descriptor received is returned for the caller to close.
    static func readFrameAndDescriptors(_ descriptor: Int32) throws -> (Data, [Int32]) {
        var header = [UInt8](repeating: 0, count: 4)
        let space = cmsgSpace(MemoryLayout<Int32>.size * 4)
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
        defer { control.deallocate() }
        memset(control, 0, space)
        var controlLength = 0
        var flags: Int32 = 0
        var received = 0
        repeat {
            received = header.withUnsafeMutableBytes { raw -> Int in
                var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
                var message = msghdr()
                message.msg_iov = withUnsafeMutablePointer(to: &vector) { $0 }
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = .init(space)
                let count = recvmsg(descriptor, &message, 0)
                controlLength = count >= 0 ? Int(message.msg_controllen) : 0
                flags = message.msg_flags
                return count
            }
        } while received < 0 && errno == EINTR
        var descriptors: [Int32] = []
        var offset = 0
        while offset + cmsgLength(0) <= controlLength {
            let cmsg = control.advanced(by: offset).assumingMemoryBound(to: cmsghdr.self)
            let length = Int(cmsg.pointee.cmsg_len)
            guard length >= cmsgLength(0), offset + length <= controlLength else { break }
            if cmsg.pointee.cmsg_level == SOL_SOCKET && cmsg.pointee.cmsg_type == SCM_RIGHTS {
                for index in 0..<((length - cmsgLength(0)) / MemoryLayout<Int32>.size) {
                    descriptors.append(control.advanced(by: offset + cmsgLength(0) + index * 4).load(as: Int32.self))
                }
            }
            offset += cmsgSpace(length - cmsgLength(0))
        }
        do {
            guard received > 0, flags & Int32(MSG_CTRUNC) == 0 else { throw WorkerError.authenticationFailed }
            var bytes = Data(header[0..<received])
            if received < 4 { bytes.append(try readExactly(4 - received, from: descriptor)) }
            let count = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard count > 0, count <= 1 << 20 else { throw WorkerError.authenticationFailed }
            return (try readExactly(Int(count), from: descriptor), descriptors)
        } catch {
            descriptors.forEach { close($0) }
            throw error
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = writeNoSignal(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posix("write control frame")
                }
                offset += written
            }
        }
    }

    /// L01C1: `CMSG_ALIGN`, 4 on Darwin and `sizeof(size_t)` on Linux.
    private static func cmsgAlign(_ length: Int) -> Int {
        (length + controlMessageAlignment - 1) & ~(controlMessageAlignment - 1)
    }
    private static func cmsgLength(_ length: Int) -> Int { cmsgAlign(MemoryLayout<cmsghdr>.size) + length }
    private static func cmsgSpace(_ length: Int) -> Int { cmsgAlign(MemoryLayout<cmsghdr>.size) + cmsgAlign(length) }

    static func acceptOwner(listener: Int32, expectedUID: uid_t) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let connection = LibC.accept(listener, nil, nil)
                    guard connection >= 0 else { throw Self.posix("accept owner connection") }
                    // L01C1: getpeereid on Darwin, SO_PEERCRED on Linux.
                    guard let peer = peerCredentials(connection), peer.uid == expectedUID else {
                        close(connection); throw WorkerError.authenticationFailed
                    }
                    // Set explicitly rather than relying on inheritance from the
                    // listener: a write to a departed peer must fail, not kill the worker.
                    var timeout = timeval(tv_sec: 5, tv_usec: 0)
                    guard setNoSigPipe(connection) == 0,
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
                let written = writeNoSignal(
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
                let received = LibC.read(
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

    static func unixAddress(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else {
            throw WorkerError.invalidPlan("control socket path length")
        }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        setSocketAddressLength(&address)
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
