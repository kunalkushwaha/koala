#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // L08G: swift-crypto on Linux, the same API
#endif
import Foundation
@_spi(Testing) @testable import KoalaAPI
@testable import KoalaBroker
@testable import KoalaConfiguration
import KoalaCore
@testable import KoalaExecution
import KoalaImage
import KoalaInstall
@testable import KoalaLogs
@testable import KoalaManager
@testable import KoalaNetwork
@testable import KoalaRelease
@testable import KoalaRuntimeBundle
import KoalaTransferHost
@testable import KoalaWorker

/// S02A1: one fuzz target per attacker-facing decoder (fuzz/inventory.json).
/// A target returns what it decoded (compared through `stableDescription`); a thrown error
/// is the expected outcome for malformed input. A trap, a hang or unbounded
/// resource use is a finding.
typealias FuzzTarget = @Sendable (Data) throws -> Any

enum FuzzTargets {
    static let all: [String: FuzzTarget] = [
        // Shared JSON parsing (every API body, worker responses, manifests).
        "strict-json-document": { try StrictJSONDocument.parse($0).canonicalData.count },
        "strict-json-api": { try StrictJSON.canonicalObject($0).count },
        // Untrusted JSON read with Foundation's parser goes through BoundedJSON (S02A2, F2).
        "foundation-json": { try BoundedJSON.object($0) },
        // Source 2: local API clients.
        "configuration": { try ConfigurationParser.validate($0) },
        "vm-spec": { try ConfigurationParser.validateVMSpec($0) },
        "execution-request": { try ExecutionRoutes.decode($0) },
        "worker-stream-control": { try UnixWorkerStreamSession.decodeControl($0) },
        "transfer-metadata": { try TransferFrame.decodeMetadata($0) },
        "transfer-content": { try TransferFrame.decodeContent($0) },
        "api-cursor": { try CursorCodec(keyData: fixedKey).decode(text($0)) },
        "logs-cursor": { LogCursorCodec(key: SymmetricKey(data: fixedKey)).decode(text($0)) as Any },
        "events-cursor": { EventCursorCodec(key: SymmetricKey(data: fixedKey)).decode(text($0)) as Any },
        "oci-reference": { try OCIReference.parse(text($0)) },
        "ipv4": { IPv4.parse(text($0)) as Any },
        "network-ready-listeners": { data in  // the helper's ready report (DedicatedNetworkSessionProvider)
            let detail = try BoundedJSON.object(data)  // as DedicatedNetworkSessionProvider.ingest
            return try DedicatedNetworkSessionProvider.boundListeners(detail, requested: requestedListeners)
        },
        "network-events": { try networkEvents($0) },  // the helper's event lines, in sequence (S02A2B2)
        // Source 1: the guest.
        "transfer-agent-codec": { try TransferAgentCodec.decode($0) },
        "transfer-agent-framing": { try framing($0) },
        "transfer-receiver": { try receiver($0) },
        "transfer-path": { try path($0) },
        "guest-result": { try WorkerBackendChecks.parseGuestResult($0, observedAt: "2026-01-01T00:00:00Z") },
        "transfer-committed": { TransferAgentFraming.committedDigest($0) as Any },
        "execution-log-frame": { try logFrame($0) },
        "log-record": { LogRecordCodec.decode($0, at: 0) },
        "guest-secret-bundle": { try GuestSecretBundleCodec.decode([UInt8]($0)) },
        // Source 3: registries and downloaded artifacts.
        "registry-challenge": { try RegistryChallenge.parse(text($0)) },
        "runtime-manifest": { try RuntimeManifestParser.parseManifest($0, limits: RuntimeBundleLimits()).canonical.count },
        "runtime-signature": { try RuntimeManifestParser.parseEnvelope($0, limits: RuntimeBundleLimits()) },
        "catalog-entry": { try CatalogManifestParser.parse($0, maximumBytes: 64 * 1_024).canonical.count },
        "install-manifest": { try InstallManifest.parse($0) },
        "release-signature": { try releaseSignature($0) },
        // Source 4: the worker, as seen by the manager (and the reverse).
        "worker-stream-server": { try WorkerStreamFrameCodec.decodeServer($0) },
        "worker-stream-client": { try WorkerStreamFrameCodec.decodeClient($0) },
        // Source 5: the credential broker and agent templates (S02A2C).
        "broker-json": { try BrokerJSON.object($0) },
        "broker-body": { try brokerBodyPolicy.checkBody([UInt8]($0), contentType: "application/json"); return "accepted" },
        "broker-policy": { try BrokerPolicy.parse($0).name },
        "broker-policy-template": { try PolicyTemplate.parse($0).name },
        "template-index": { data in
            // The signature envelope is decoded before it is verified, so
            // both of the tap's files are inputs.
            let envelope = (try? TemplateIndex.verifySignature(data, payload: Data(), trust: [:])) ?? "refused"
            let index = (try? TemplateIndex.parse(data).entries.count).map(String.init) ?? "refused"
            return envelope + "/" + index
        },
        "vm-template": { try VMTemplate.parse($0).name },
    ]

    /// The reference policy's body rules: JSON up to 64 KiB, `model` pinned.
    static let brokerBodyPolicy: BrokerPolicy = try! BrokerPolicy.parse(Data(brokerPolicyJSON.utf8))
    static let brokerPolicyJSON = #"{"add":[{"header":"authorization","value":"Bearer {key:api}"}],"body":{"contentTypes":["application/json"],"fieldAllow":{"model":["model-a"]},"maxKiB":64},"name":"openai-main","perVM":{"concurrency":4,"idleSeconds":10,"requestsPerMinute":60,"responseMiB":8,"timeoutSeconds":60},"requestHeaders":["content-type"],"responseHeaders":["content-type"],"rules":[{"method":"POST","path":"/v1/chat/completions"}],"upstream":{"origin":"https://api.example.com"},"keys":{"api":"openai-main"},"version":2}"#

    /// Oracle self-tests (S02A1 AC3): each must be reported as a finding.
    static let selfTests: [String: FuzzTarget] = [
        // Crash and hang on the 100th call, so a campaign is certain to reach them.
        "selftest-crash": { _ in
            if SelfTestSink.shared.tick() == 100 { fatalError("selftest-crash") }
            return "ok"
        },
        "selftest-hang": { _ in
            if SelfTestSink.shared.tick() == 100 { while true { usleep(100_000) } }
            return "ok"
        },
        "selftest-grow": { data in
            SelfTestSink.shared.keep(Data(repeating: 0x5a, count: 1 << 20)); return "ok"  // touched pages count toward RSS
        },
        "selftest-fd": { _ in
            _ = open("/dev/null", O_RDONLY); return "ok"
        },
    ]

    static let fixedKey = Data(repeating: 7, count: 32)

    /// S02A2B2: event lines applied in order to one session's state. A
    /// refused line must leave the state unchanged, and an accepted one
    /// must keep the flow, sequence and revision invariants.
    static func networkEvents(_ data: Data) throws -> Any {
        var state = NetworkEventState(
            runId: "run-fuzz", maxFlows: 2, requested: requestedListeners, phase: .opened, lastSequence: 0,
            routeRevision: 1, activeFlows: 0, openedFlows: 0, closedFlows: 0, denialEvents: 0,
            published: [], closeReason: nil)
        var kinds: [String] = []
        for line in data.split(separator: 0x0a, omittingEmptySubsequences: false).prefix(64) {
            let before = state
            guard let kind = try? state.apply(Data(line)) else {
                precondition(state == before, "a refused event changed the session state")
                continue
            }
            kinds.append(kind)
            precondition((0...state.maxFlows).contains(state.activeFlows), "active flows out of range")
            precondition(state.lastSequence == before.lastSequence + 1, "sequence did not advance by one")
            precondition(state.routeRevision >= before.routeRevision, "route revision went back")
            precondition((state.closeReason?.count ?? 0) <= 600, "close reason unbounded")
            // W08D3: a denial is reported exactly for frame-denied, within the
            // audit transition grammar and length, whatever its detail held.
            precondition((kind == "frame-denied") == (state.denial != nil), "denial without frame-denied")
            // W17C: counters change only on a counters event, and never go back.
            if kind != "counters" { precondition(state.counters == before.counters, "counters changed by \(kind)") }
            precondition(state.counters.guestSentBytes >= before.counters.guestSentBytes
                && state.counters.guestReceivedBytes >= before.counters.guestReceivedBytes
                && state.counters.guestSentPackets >= before.counters.guestSentPackets
                && state.counters.guestReceivedPackets >= before.counters.guestReceivedPackets, "counters went back")
            if let denial = state.denial {
                let transition = Array(denial.transition.utf8)
                precondition((1...64).contains(transition.count), "denial transition length")
                precondition(transition.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0)
                    || $0 == 0x2d || $0 == 0x2e }, "denial transition grammar")
            }
        }
        return kinds
    }

    static let requestedListeners = [
        NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1", hostPort: 8080, guestPort: 80),
        NetworkPublishedPort(protocolName: .udp, scope: .loopback, hostAddress: "127.0.0.1", hostPort: 0, guestPort: 53),
    ]

    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// The first byte chooses the chunk size, so a frame's split points vary.
    private static func framing(_ data: Data) throws -> String {
        guard let first = data.first else { return "empty" }
        var parser = TransferAgentFraming.Parser(allowed: TransferAgentFraming.fromGuestAgentTypes)
        let step = Int(first % 64) + 1
        var frames = 0
        var index = data.startIndex + 1
        while index < data.endIndex {
            let end = min(index + step, data.endIndex)
            frames += try parser.append(data[index..<end]).count
            index = end
        }
        return "\(frames)"
    }

    /// Frames separated by 0xFF 0xFE, decoded and fed to one receiver in order.
    private static func receiver(_ data: Data) throws -> String {
        var receiver = TransferReceiver(maxEntries: 16, maxTotalBytes: 1 << 20, maxEntryBytes: 1 << 16)
        var accepted = 0
        for body in split(data, separator: [0xFF, 0xFE]) {
            try receiver.accept(try TransferAgentCodec.decode(body)); accepted += 1
        }
        return "\(accepted)"
    }

    private static func path(_ data: Data) throws -> String {
        let parts = split(data, separator: [0x00])
        let components = try TransferPath.components(text(parts[0]))
        if parts.count > 1 { try TransferPath.validateLinkTarget(text(parts[1]), linkPath: text(parts[0])) }
        return components.joined(separator: "/")
    }

    private static func logFrame(_ data: Data) throws -> Any {
        guard let first = data.first else { return "empty" }
        let body = Data(data.dropFirst())
        let frame: LocalWebSocketOutbound = first & 1 == 0 ? .binary(body) : .text(body)
        if first & 2 == 0 { return try ExecutionLogIngestor.decode(frame) }
        return try ExecutionLogIngestor.channels(frame)
    }

    private static func releaseSignature(_ data: Data) throws -> String {
        let parts = split(data, separator: [0x00])
        return try ReleaseSignature.verify(parts[0], payload: parts.count > 1 ? parts[1] : Data(),
                                           trust: ["koala-release-1": Data(repeating: 1, count: 32)])
    }

    static func split(_ data: Data, separator: [UInt8]) -> [Data] {
        var parts: [Data] = []
        var start = data.startIndex
        var index = data.startIndex
        while index + separator.count <= data.endIndex {
            if data[index..<(index + separator.count)].elementsEqual(separator) {
                parts.append(Data(data[start..<index])); index += separator.count; start = index
            } else { index += 1 }
        }
        parts.append(Data(data[start..<data.endIndex]))
        return parts
    }
}

final class SelfTestSink: @unchecked Sendable {
    static let shared = SelfTestSink()
    private let lock = NSLock()
    private var kept: [Data] = []
    private var calls = 0
    func keep(_ data: Data) { lock.withLock { kept.append(data) } }
    func tick() -> Int { lock.withLock { calls += 1; return calls } }
}
