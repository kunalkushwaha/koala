import Foundation
import KoalaAPI
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaLogs

// W08B2: SSE audit events over a real store.

private struct World {
    let root: URL
    let store: StateStore
    let service: EventsService

    init() throws {
        root = URL(fileURLWithPath: "/tmp/kev-\(UUID().uuidString.prefix(8).lowercased())")
        store = try StateStore(root: root.appendingPathComponent("state"))
        service = EventsService(store: store, codec: EventCursorCodec(), streamsPerUID: 2,
                                poll: .milliseconds(10), heartbeat: .milliseconds(60))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func record(_ kind: AuditKind, vm: String, at: String = "2027-01-01T00:00:00.000Z",
                retainUntil: String = "2099-01-01T00:00:00.000Z") async throws {
        _ = try await store.recordAudit(try AuditEventInput(kind: kind, vmID: vm),
                                        id: UUID().uuidString.lowercased(), at: at, retainUntil: retainUntil)
    }

    func open(_ query: [String: String] = [:], lastEventID: String? = nil, uid: UInt32 = 501) async -> APIResponse {
        await service.handle(APIRequest(
            method: "GET", path: "/v1/events", query: query,
            headers: lastEventID.map { ["last-event-id": $0] } ?? [:], peerUID: uid))
    }
}

/// Reads blocks until `count` events (or an end/timeout).
private func blocks(_ response: APIResponse, until count: Int) async throws -> [(String, [String: String])] {
    let stream = try #require(response.stream)
    var text = ""
    var parsed: [(String, [String: String])] = []
    while parsed.filter({ $0.0 != "comment" }).count < count, let chunk = try await stream.next() {
        text += String(decoding: chunk, as: UTF8.self)
        while let range = text.range(of: "\n\n") {
            let block = String(text[..<range.lowerBound]); text = String(text[range.upperBound...])
            if block.hasPrefix(":") { parsed.append(("comment", [:])); continue }
            var fields: [String: String] = [:]
            for line in block.split(separator: "\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                #expect(parts.count == 2, "one field per line: \(line)")
                fields[String(parts[0])] = String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
            parsed.append((fields["event"] ?? "message", fields))
        }
    }
    await stream.cancel()
    return parsed
}

@Test func eventsStreamInOrderAndResumeByEitherPosition() async throws {
    let w = try World(); defer { w.remove() }
    for index in 0..<5 { try await w.record(.vmStarted, vm: "vm-\(index)") }
    let all = try await blocks(await w.open(["follow": "false"]), until: 5)
    #expect(all.map { $0.1["id"] } == ["1", "2", "3", "4", "5"].map(Optional.some))
    #expect(all.allSatisfy { $0.0 == "vm.started" })
    let third = try #require(all[2].1["data"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
    let cursor = try #require(third["cursor"] as? String)
    let byHeader = try await blocks(await w.open(["follow": "false"], lastEventID: "3"), until: 2)
    let byCursor = try await blocks(await w.open(["follow": "false", "cursor": cursor]), until: 2)
    #expect(byHeader.map { $0.1["id"] } == ["4", "5"] && byCursor.map { $0.1["id"] } == ["4", "5"])

    // Following picks up rows projected later, once each, and heartbeats
    // between them carry no id.
    let follow = await w.open([:], lastEventID: "5")
    let stream = try #require(follow.stream)
    // Idle first: the only thing that can arrive is a heartbeat comment.
    let idle = String(decoding: try #require(try await stream.next()), as: UTF8.self)
    #expect(idle == ": heartbeat\n\n", "a heartbeat comment while idle carries no id")
    try await w.record(.vmStopped, vm: "vm-9")
    var text = ""
    while !text.contains("id: 6"), let chunk = try await stream.next() {
        text += String(decoding: chunk, as: UTF8.self)
    }
    await stream.cancel()
    #expect(text.contains("id: 6\nevent: vm.stopped\n") && !text.contains("id: 7"))
}

@Test func resumeInputsAreValidatedAndBound() async throws {
    let w = try World(); defer { w.remove() }
    try await w.record(.vmStarted, vm: "vm-a")
    let token = w.service.codec.encode(uid: 501, after: 0)
    for (response, code) in [
        (await w.open(["cursor": token], lastEventID: "1"), "INVALID_ARGUMENT"),        // conflict
        (await w.open(["cursor": token], uid: 777), "INVALID_CURSOR"),                  // another user
        (await w.open(["cursor": "forged"]), "INVALID_CURSOR"),
        (await w.open([:], lastEventID: "-4"), "INVALID_ARGUMENT"),
        (await w.open(["surprise": "1"]), "INVALID_ARGUMENT"),
    ] {
        let error = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any]
        #expect(response.status == 400 && error?["code"] as? String == code)
    }
    let agreeing = await w.open(["cursor": token], lastEventID: "0")
    #expect(agreeing.status == 200, "agreeing inputs are fine")
    await agreeing.stream?.cancel()
}

@Test func prunedHistoryIsAnExplicitGap() async throws {
    let w = try World(); defer { w.remove() }
    for index in 0..<4 {
        try await w.record(.vmStarted, vm: "vm-\(index)", retainUntil: index < 3 ? "2027-01-01T00:00:01.000Z" : "2099-01-01T00:00:00.000Z")
    }
    _ = try await w.store.pruneAudit(before: "2027-06-01T00:00:00.000Z")
    let seen = try await blocks(await w.open(["follow": "false"], lastEventID: "1"), until: 2)
    #expect(seen.first?.0 == "event-gap")
    let gap = try #require(seen.first?.1["data"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
    #expect(gap["from"] as? Int == 2 && gap["firstAvailable"] as? Int == 4)
    #expect(seen.last?.1["id"] == "4")
    // Everything pruned: the high-water still reveals the gap.
    _ = try await w.store.pruneAudit(before: "2100-01-01T00:00:00.000Z")
    let empty = try await blocks(await w.open(["follow": "false"], lastEventID: "2"), until: 1)
    #expect(empty.first?.0 == "event-gap")
    // A caller already at the end sees no gap.
    let current = try await blocks(await w.open(["follow": "false"], lastEventID: "4"), until: 1)
    #expect(current.isEmpty)
}

@Test func vmFilterAndPerUserQuota() async throws {
    let w = try World(); defer { w.remove() }
    for vm in ["a", "b", "a", "b", "a"] { try await w.record(.vmStarted, vm: "vm-\(vm)") }
    let filtered = try await blocks(await w.open(["follow": "false", "vmId": "vm-a"]), until: 3)
    #expect(filtered.map { $0.1["id"] } == ["1", "3", "5"])
    let one = await w.open([:], uid: 900)
    let two = await w.open([:], uid: 900)
    let third = await w.open([:], uid: 900)
    #expect(one.status == 200 && two.status == 200 && third.status == 429)
    let other = await w.open([:], uid: 901)
    #expect(other.status == 200, "per user")
    await one.stream?.cancel()
    let again = await w.open([:], uid: 900)
    #expect(again.status == 200)
}

@Test func aHoleInTheMiddleIsAGap() async throws {
    let w = try World(); defer { w.remove() }
    // Rows 2 and 3 were written under a short retention, rows 1 and 4 not.
    for (index, short) in [false, true, true, false].enumerated() {
        try await w.record(.vmStarted, vm: "vm-\(index)",
                           retainUntil: short ? "2027-01-01T00:00:01.000Z" : "2099-01-01T00:00:00.000Z")
    }
    _ = try await w.store.pruneAudit(before: "2027-06-01T00:00:00.000Z")
    let seen = try await blocks(await w.open(["follow": "false"], lastEventID: "0"), until: 3)
    #expect(seen.map(\.0) == ["vm.started", "event-gap", "vm.started"])
    #expect(seen.map { $0.1["id"] } == ["1", nil, "4"])
}
