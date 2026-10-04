import CryptoKit
import Foundation
import KoalaAPI
import KoalaCore

// W08B2: `GET /v1/events`, server-sent audit events resumable by
// `Last-Event-ID` or a signed cursor, with an explicit `event-gap`.

struct EventCursorCodec: Sendable {
    struct Payload: Codable, Equatable { let v: Int; let uid: UInt32; let after: Int64 }
    private let key: SymmetricKey
    init(key: SymmetricKey = SymmetricKey(size: .bits256)) { self.key = key }

    func encode(uid: UInt32, after: Int64) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let payload = (try? encoder.encode(Payload(v: 1, uid: uid, after: after))) ?? Data()
        return (payload + Data(HMAC<SHA256>.authenticationCode(for: payload, using: key)))
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func decode(_ token: String) -> Payload? {
        guard token.utf8.count <= 1_024 else { return nil }
        var value = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let combined = Data(base64Encoded: value), combined.count > 32 else { return nil }
        let payload = combined.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(combined.suffix(32), authenticating: payload, using: key),
              let decoded = try? JSONDecoder().decode(Payload.self, from: payload),
              decoded.v == 1, decoded.after >= 0 else { return nil }
        return decoded
    }
}

public final class EventsService: @unchecked Sendable {
    let store: StateStore
    let codec: EventCursorCodec
    let quota: FollowerQuota
    let poll: Duration
    let heartbeat: Duration
    static let batch = 256

    public convenience init(store: StateStore, streamsPerUID: Int = 8,
                            poll: Duration = .milliseconds(250), heartbeat: Duration = .seconds(15)) {
        self.init(store: store, codec: EventCursorCodec(), streamsPerUID: streamsPerUID,
                  poll: poll, heartbeat: heartbeat)
    }

    init(store: StateStore, codec: EventCursorCodec, streamsPerUID: Int, poll: Duration, heartbeat: Duration) {
        self.store = store; self.codec = codec; self.quota = FollowerQuota(limit: streamsPerUID)
        self.poll = poll; self.heartbeat = heartbeat
    }

    public func handle(_ request: APIRequest) async -> APIResponse {
        func fail(_ status: Int, _ code: String, _ message: String) -> APIResponse {
            .failure(status: status, code: code, message: message, retryable: status == 429,
                     requestID: request.requestID)
        }
        guard Set(request.query.keys).isSubset(of: ["cursor", "vmId", "follow"]) else {
            return fail(400, "INVALID_ARGUMENT", "Unknown events parameter.")
        }
        if let follow = request.query["follow"], !["true", "false"].contains(follow) {
            return fail(400, "INVALID_ARGUMENT", "follow is true or false.")
        }
        if let vm = request.query["vmId"], vm.isEmpty || vm.utf8.count > 64 {
            return fail(400, "INVALID_ARGUMENT", "vmId is invalid.")
        }
        var after: Int64?
        if let header = request.headers["last-event-id"] {
            guard let value = Int64(header), value >= 0 else {
                return fail(400, "INVALID_ARGUMENT", "Last-Event-ID is not an event sequence.")
            }
            after = value
        }
        if let token = request.query["cursor"] {
            guard let cursor = codec.decode(token), cursor.uid == request.peerUID else {
                return fail(400, "INVALID_CURSOR", "The events cursor is invalid for this caller.")
            }
            if let after, after != cursor.after {
                return fail(400, "INVALID_ARGUMENT", "Last-Event-ID and cursor disagree.")
            }
            after = cursor.after
        }
        guard quota.acquire(request.peerUID) else {
            return fail(429, "RESOURCE_EXHAUSTED", "Too many event streams for this user.")
        }
        return APIResponse(
            status: 200,
            headers: ["Content-Type": "text/event-stream", "Cache-Control": "no-store",
                      "X-Request-ID": request.requestID],
            stream: EventStream(service: self, uid: request.peerUID, after: after,
                                vmID: request.query["vmId"], follow: request.query["follow"] != "false"))
    }
}

/// One SSE stream. Each `next()` returns a block of whole events.
final class EventStream: APIResponseStream, @unchecked Sendable {
    private let service: EventsService
    private let uid: UInt32
    private let vmID: String?
    private let follow: Bool
    private let lock = NSLock()
    private var after: Int64?
    private var started = false
    private var ended = false
    private var released = false

    init(service: EventsService, uid: UInt32, after: Int64?, vmID: String?, follow: Bool) {
        self.service = service; self.uid = uid; self.after = after; self.vmID = vmID; self.follow = follow
    }

    func next() async throws -> Data? {
        if lock.withLock({ ended }) { release(); return nil }
        if !lock.withLock({ started }) {
            lock.withLock { started = true }
            if lock.withLock({ after }) == nil {
                // No position: start at the oldest retained event.
                let (_, first) = try await service.store.auditEvents(after: 0, limit: 1)
                let highWater = try await service.store.auditHighWater()
                lock.withLock { after = max(0, (first ?? highWater + 1) - 1) }
            }
        }
        var idle: Duration = .zero
        while !Task.isCancelled {
            let position = lock.withLock { after } ?? 0
            // Sequences are contiguous apart from pruning, so any jump is a
            // gap. The high-water is read first: rows at or below it were
            // committed, so if they are absent they were pruned.
            let highWater = try await service.store.auditHighWater()
            let (events, _) = try await service.store.auditEvents(after: position, limit: EventsService.batch)
            var output = Data()
            let reached = events.first?.sequence ?? (highWater + 1)
            if reached > position + 1 && highWater > position {
                output += gap(from: position + 1, available: reached)
                lock.withLock { after = reached - 1 }
            }
            var expected = max(position, reached - 1) + 1
            for event in events {
                if event.sequence > expected { output += gap(from: expected, available: event.sequence) }
                if vmID == nil || event.event.vmID == vmID { output += block(event) }
                expected = event.sequence + 1
            }
            if let last = events.last { lock.withLock { after = last.sequence } }
            if !output.isEmpty { return output }
            if !events.isEmpty { continue }   // every row was filtered out
            if !follow { lock.withLock { ended = true }; release(); return nil }
            try await Task.sleep(for: service.poll)
            idle += service.poll
            if idle >= service.heartbeat { return Data(": heartbeat\n\n".utf8) }
        }
        release()
        return nil
    }

    private func gap(from: Int64, available: Int64) -> Data {
        let data = (try? JSONSerialization.data(withJSONObject: [
            "from": from, "firstAvailable": available,
            "cursor": service.codec.encode(uid: uid, after: available - 1),
        ], options: [.sortedKeys])) ?? Data()
        return Data("event: event-gap\ndata: ".utf8) + data + Data("\n\n".utf8)
    }

    func cancel() async { release() }

    private func block(_ record: AuditEventRecord) -> Data {
        let event = record.event
        var object: [String: Any] = [
            "sequence": record.sequence, "recordedAt": record.recordedAt, "kind": event.kind.rawValue,
            "cursor": service.codec.encode(uid: uid, after: record.sequence),
        ]
        let optional: [(String, Any?)] = [
            ("operationId", event.operationID), ("vmId", event.vmID), ("runId", event.runID),
            ("executionId", event.executionID), ("transition", event.transition),
            ("errorCode", event.errorCode), ("grantDigest", event.grantDigest), ("count", event.count),
        ]
        for (key, value) in optional { if let value { object[key] = value } }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Data("id: \(record.sequence)\nevent: \(event.kind.rawValue)\ndata: ".utf8) + data + Data("\n\n".utf8)
    }

    private func release() {
        let first = lock.withLock { () -> Bool in defer { released = true }; return !released }
        if first { service.quota.release(uid) }
    }
}

public enum EventRoutes {
    public static func make(service: EventsService) -> [APIRoute] {
        [APIRoute(method: "GET", pathPattern: "/v1/events") { request in await service.handle(request) }]
    }
}
