import CryptoKit
import Foundation
import KoalaAPI
import KoalaCore

// W08B1: `GET /v1/vms/{id}/logs`, paged or followed (NDJSON), resumable by a
// signed cursor bound to the caller, VM, run and source.

/// What a log cursor binds. `streams` maps a channel to its stream ID and the
/// next sequence to read.
struct LogCursor: Codable, Equatable {
    let v: Int
    let uid: UInt32
    let vm: String
    let run: String
    let source: String
    var streams: [String: Position]

    struct Position: Codable, Equatable {
        let id: String
        var next: Int64
    }
}

struct LogCursorCodec: Sendable {
    private let key: SymmetricKey

    init(key: SymmetricKey = SymmetricKey(size: .bits256)) { self.key = key }

    func encode(_ cursor: LogCursor) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = (try? encoder.encode(cursor)) ?? Data()
        let signature = Data(HMAC<SHA256>.authenticationCode(for: payload, using: key))
        return (payload + signature).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func decode(_ token: String) -> LogCursor? {
        guard token.utf8.count <= 4_096 else { return nil }
        var value = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let combined = Data(base64Encoded: value), combined.count > 32 else { return nil }
        let payload = combined.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(combined.suffix(32), authenticating: payload, using: key),
              let cursor = try? JSONDecoder().decode(LogCursor.self, from: payload), cursor.v == 1,
              cursor.streams.values.allSatisfy({ $0.next >= 1 }) else { return nil }
        return cursor
    }
}

/// Concurrent followers per peer UID, independent of attach and transfers.
final class FollowerQuota: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var counts: [UInt32: Int] = [:]
    init(limit: Int) { self.limit = limit }
    func acquire(_ uid: UInt32) -> Bool {
        lock.withLock {
            guard counts[uid, default: 0] < limit else { return false }
            counts[uid, default: 0] += 1
            return true
        }
    }
    func release(_ uid: UInt32) { lock.withLock { counts[uid, default: 1] -= 1 } }
    func count(_ uid: UInt32) -> Int { lock.withLock { counts[uid, default: 0] } }
}

/// Stateless apart from immutable references (the store and spool are
/// actors themselves), so it is a plain class.
public final class LogsService: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case invalid(String), notFound, staleRun, expired, invalidCursor, quota
    }

    struct Query {
        let uid: UInt32
        let vmID: String
        let runID: String
        let source: String   // "serial" or an execution ID
        let executionID: String?
        let channels: Set<LogChannel>
        let limit: Int
        let cursor: LogCursor?
    }

    private let store: StateStore
    private let spool: LogSpool
    private let codec: LogCursorCodec
    let quota: FollowerQuota
    private let poll: Duration
    private let heartbeat: Duration

    public convenience init(store: StateStore, spool: LogSpool, followersPerUID: Int = 8,
                poll: Duration = .milliseconds(250), heartbeat: Duration = .seconds(5)) {
        self.init(store: store, spool: spool, codec: LogCursorCodec(), followersPerUID: followersPerUID,
                  poll: poll, heartbeat: heartbeat)
    }

    init(store: StateStore, spool: LogSpool, codec: LogCursorCodec, followersPerUID: Int,
         poll: Duration, heartbeat: Duration) {
        self.store = store; self.spool = spool; self.codec = codec
        self.quota = FollowerQuota(limit: followersPerUID)
        self.poll = poll; self.heartbeat = heartbeat
    }

    // MARK: Request handling

    public func handle(_ request: APIRequest) async -> APIResponse {
        do {
            let query = try parse(request)
            if request.query["follow"] == "true" {
                guard quota.acquire(query.uid) else { throw Failure.quota }
                do {
                    let start = try await resolve(query)
                    return APIResponse(
                        status: 200, headers: ["Content-Type": "application/x-ndjson",
                                               "X-Request-ID": request.requestID],
                        stream: FollowStream(service: self, query: query, cursor: start))
                } catch {
                    quota.release(query.uid)
                    throw error
                }
            }
            return .jsonObject(status: 200, try await page(query),
                               headers: ["X-Request-ID": request.requestID])
        } catch let failure as Failure {
            return Self.response(failure, request)
        } catch {
            return .failure(status: 500, code: "INTERNAL", message: "The logs could not be read.",
                            retryable: true, requestID: request.requestID)
        }
    }

    func parse(_ request: APIRequest) throws -> Query {
        let allowed: Set<String> = ["runId", "executionId", "source", "channels", "limitBytes", "cursor", "follow"]
        guard Set(request.query.keys).isSubset(of: allowed), let vmID = request.pathParameters["id"],
              let runID = request.query["runId"], !runID.isEmpty else {
            throw Failure.invalid("runId is required; unknown parameters are refused")
        }
        if let follow = request.query["follow"], !["true", "false"].contains(follow) {
            throw Failure.invalid("follow")
        }
        let executionID = request.query["executionId"]
        let serial = request.query["source"]
        guard (executionID == nil) != (serial == nil), serial == nil || serial == "serial" else {
            throw Failure.invalid("exactly one of executionId or source=serial")
        }
        var channels: Set<LogChannel>
        if let list = request.query["channels"] {
            channels = []
            for name in list.split(separator: ",", omittingEmptySubsequences: false) {
                guard let channel = LogChannel(rawValue: String(name)), channel != .serial else {
                    throw Failure.invalid("channels")
                }
                channels.insert(channel)
            }
            guard executionID != nil, !channels.isEmpty else { throw Failure.invalid("channels") }
        } else {
            channels = executionID == nil ? [.serial] : [.stdout, .stderr, .pty]
        }
        if executionID == nil { channels = [.serial] }
        var limit = 1 << 20
        if let text = request.query["limitBytes"] {
            guard let value = Int(text), (1...(4 << 20)).contains(value) else { throw Failure.invalid("limitBytes") }
            limit = value
        }
        let source = executionID ?? "serial"
        var cursor: LogCursor?
        if let token = request.query["cursor"] {
            guard let decoded = codec.decode(token), decoded.uid == request.peerUID, decoded.vm == vmID,
                  decoded.run == runID, decoded.source == source else { throw Failure.invalidCursor }
            cursor = decoded
        }
        return Query(uid: request.peerUID, vmID: vmID, runID: runID, source: source,
                     executionID: executionID, channels: channels, limit: limit, cursor: cursor)
    }

    /// The selected streams and the position to read each from.
    func resolve(_ query: Query) async throws -> LogCursor {
        guard let vm = try? await store.vm(id: query.vmID) else { throw Failure.notFound }
        guard let run = try? await store.run(id: query.runID), run.vmID == vm.id else { throw Failure.staleRun }
        var finished = run.terminationConfirmedAt != nil
        if let executionID = query.executionID {
            guard let execution = try? await store.execution(id: executionID),
                  execution.runID == run.id else { throw Failure.notFound }
            finished = finished || execution.finishedAt != nil
        }
        let streams = try await store.logStreams(runID: run.id).filter {
            $0.executionID == query.executionID && query.channels.contains($0.channel)
        }
        var cursor = query.cursor ?? LogCursor(v: 1, uid: query.uid, vm: vm.id, run: run.id,
                                               source: query.source, streams: [:])
        for (channel, position) in cursor.streams {
            // A stream the cursor knew is gone: its retention has expired.
            guard streams.contains(where: { $0.channel.rawValue == channel && $0.id == position.id }) else {
                throw Failure.expired
            }
        }
        for stream in streams where cursor.streams[stream.channel.rawValue] == nil {
            cursor.streams[stream.channel.rawValue] = .init(id: stream.id, next: 1)
        }
        // A finished source whose output is not retained has expired; it is
        // never reported as an empty success.
        if streams.isEmpty && finished && run.terminationConfirmedAt != nil { throw Failure.expired }
        return cursor
    }

    /// Reads up to `budget` payload bytes; returns entries and the advanced cursor.
    func read(_ cursor: LogCursor, budget: Int) async throws
        -> (entries: [[String: Any]], cursor: LogCursor, complete: Bool, truncated: Bool) {
        var next = cursor
        var entries: [[String: Any]] = []
        var complete = !cursor.streams.isEmpty
        var truncated = false
        let share = max(1, budget / max(1, cursor.streams.count))
        for channel in cursor.streams.keys.sorted() {
            guard let position = cursor.streams[channel] else { continue }
            let result: LogReadResult
            do { result = try await spool.read(streamID: position.id, from: position.next, maxBytes: share) }
            catch { throw Failure.expired }
            for entry in result.entries {
                switch entry {
                case .record(let sequence, let recordChannel, let bytes):
                    entries.append(["stream": position.id, "channel": recordChannel.rawValue,
                                    "sequence": sequence, "bytes": bytes.count,
                                    "data": bytes.base64EncodedString()])
                case .gap(let first, let last, let reason, let bytes):
                    entries.append(["stream": position.id, "channel": channel,
                                    "gap": ["first": first, "last": last, "reason": reason.rawValue,
                                            "bytes": bytes]])
                    if reason == .evicted || reason == .dropped || reason == .quota { truncated = true }
                }
            }
            next.streams[channel]?.next = result.nextSequence
            complete = complete && result.complete
        }
        return (entries, next, complete, truncated)
    }

    func page(_ query: Query) async throws -> [String: Any] {
        let cursor = try await resolve(query)
        let result = try await read(cursor, budget: query.limit)
        var retainUntil: String?
        for position in cursor.streams.values {
            if let stream = try? await store.logStream(id: position.id) { retainUntil = stream.retainUntil ?? retainUntil }
        }
        var retention: [String: Any] = ["perRunBytes": spool.policy.perRunBytes,
                                        "totalBytes": spool.policy.totalBytes]
        if let retainUntil { retention["retainUntil"] = retainUntil }
        return ["vmId": query.vmID, "runId": query.runID, "source": query.source,
                "entries": result.entries, "cursor": codec.encode(result.cursor),
                "complete": result.complete, "truncated": result.truncated, "retention": retention]
    }

    func encode(_ cursor: LogCursor) -> String { codec.encode(cursor) }
    var pollInterval: Duration { poll }
    var heartbeatInterval: Duration { heartbeat }

    static func response(_ failure: Failure, _ request: APIRequest) -> APIResponse {
        let (status, code, message): (Int, String, String) = switch failure {
        case .invalid(let detail): (400, "INVALID_ARGUMENT", "The logs request is invalid: \(detail).")
        case .invalidCursor: (400, "INVALID_CURSOR", "The cursor is invalid for this request.")
        case .notFound: (404, "NOT_FOUND", "The VM or execution was not found.")
        case .staleRun: (409, "STALE_RUN", "The run is not a run of this VM.")
        // W10B: a run that ended before its output was read has nothing to
        // retain; the code stays for compatibility (W10E drains it instead).
        case .expired: (410, "RETENTION_EXPIRED", "The requested output was not captured or is no longer retained.")
        case .quota: (429, "RESOURCE_EXHAUSTED", "Too many log followers for this user.")
        }
        return .failure(status: status, code: code, message: message, retryable: status == 429,
                        requestID: request.requestID)
    }
}

/// One follower: NDJSON lines from the spool at the cursor, polling for new
/// data. Nothing is buffered beyond the line being sent.
final class FollowStream: APIResponseStream, @unchecked Sendable {
    private let service: LogsService
    private let query: LogsService.Query
    private let lock = NSLock()
    private var cursor: LogCursor
    private var ended = false
    private var released = false

    init(service: LogsService, query: LogsService.Query, cursor: LogCursor) {
        self.service = service; self.query = query; self.cursor = cursor
    }

    func next() async throws -> Data? {
        if lock.withLock({ ended }) { release(); return nil }
        let poll = service.pollInterval
        let heartbeat = service.heartbeatInterval
        var idle: Duration = .zero
        while !Task.isCancelled {
            var current = lock.withLock { cursor }
            do {
                // Streams created after the follow began join it.
                let resolved = try await service.resolve(LogsService.Query(
                    uid: query.uid, vmID: query.vmID, runID: query.runID, source: query.source,
                    executionID: query.executionID, channels: query.channels, limit: query.limit,
                    cursor: current))
                current = resolved
                let result = try await service.read(current, budget: 64 << 10)
                lock.withLock { cursor = result.cursor }
                if !result.entries.isEmpty {
                    let token = service.encode(result.cursor)
                    return Self.lines(result.entries.map { $0.merging(["v": 1, "cursor": token]) { a, _ in a } })
                }
                if result.complete {
                    lock.withLock { ended = true }
                    return Self.lines([["v": 1, "type": "end", "reason": "complete", "cursor": token(result.cursor)]])
                }
            } catch LogsService.Failure.expired {
                lock.withLock { ended = true }
                return Self.lines([["v": 1, "type": "end", "reason": "retention-expired",
                                    "cursor": token(current)]])
            }
            try await Task.sleep(for: poll)
            idle += poll
            if idle >= heartbeat {
                return Self.lines([["v": 1, "type": "heartbeat", "cursor": token(current)]])
            }
        }
        release()
        return nil
    }

    func cancel() async { release() }

    private func token(_ cursor: LogCursor) -> String {
        // The codec is a value; encoding needs no actor hop.
        service.codecSnapshot.encode(cursor)
    }

    private func release() {
        let first = lock.withLock { () -> Bool in
            defer { released = true }
            return !released
        }
        if first { service.quota.release(query.uid) }
    }

    static func lines(_ objects: [[String: Any]]) -> Data {
        var data = Data()
        for object in objects {
            if let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                data.append(line); data.append(0x0a)
            }
        }
        return data
    }
}

extension LogsService {
    var codecSnapshot: LogCursorCodec { codec }
}

public enum LogRoutes {
    public static func make(service: LogsService) -> [APIRoute] {
        [APIRoute(method: "GET", pathPattern: "/v1/vms/{id}/logs") { request in
            await service.handle(request)
        }]
    }
}
