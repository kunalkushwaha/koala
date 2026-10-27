#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // L08G: swift-crypto on Linux, the same API
#endif
import Foundation
import KoalaSystem
@_spi(Testing) @testable import KoalaAPI
import KoalaCore
@testable import KoalaLogs
import KoalaTransferHost
@testable import KoalaWorker
import Testing

/// L06G1: the contract fixtures are written for linux/arm64. This host reads
/// them with its own guest platform (unchanged on an ARM64 host).
private func hostData(contentsOf url: URL) throws -> Data {
    let data = try Data(contentsOf: url)
    guard HostPlatform.guest != "linux/arm64" else { return data }
    return Data(String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest).utf8)
}

/// Writes the checked-in seed corpus, `fuzz/corpus/<target>/<sha256>`, from the
/// production encoders, the contract fixtures and boundary cases. Run with
/// KOALA_FUZZ_WRITE_SEEDS=1; the normal suite only replays the files.
@Test func writeSeedCorpus() throws {
    guard ProcessInfo.processInfo.environment["KOALA_FUZZ_WRITE_SEEDS"] != nil else { return }
    for (target, inputs) in try seeds() {
        let directory = FuzzRepository.root.appendingPathComponent("fuzz/corpus/\(target)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for input in inputs {
            try input.write(to: directory.appendingPathComponent(FuzzRepository.digest(input)))
        }
    }
}

private func fixture(_ path: String) throws -> Data {
    try hostData(contentsOf: FuzzRepository.root.appendingPathComponent("docs/contracts/fixtures/\(path)"))
}

private func utf8(_ values: String...) -> [Data] { values.map { Data($0.utf8) } }

private func seeds() throws -> [String: [Data]] {
    let json = utf8("{}", "[]", "{\"a\":[1,2,{\"b\":null}],\"c\":\"\\u00e9\"}", "{\"a\":1,\"a\":2}", "[1e400]",
                    "{\"k\":\"" + String(repeating: "x", count: 300) + "\"}",
                    String(repeating: "[", count: 200) + String(repeating: "]", count: 200))
    let entry = TransferEntry(path: "dir/file.txt", type: .regular, mode: 0o644, size: 5,
                              sha256: String(repeating: "a", count: 64))
    let link = TransferEntry(path: "dir/link", type: .symlink, mode: 0o777, target: "file.txt")
    let frames: [TransferFrame] = [
        .entry(entry), .entry(link), .entry(TransferEntry(path: "dir", type: .directory, mode: 0o755)),
        .content(transferOffset: 0, entryOffset: 0, bytes: Data("hello".utf8)),
        .manifest(digest: "sha256:" + String(repeating: "b", count: 64), entries: 2, bytes: 5),
        .ack(bytes: 5, entries: 2), .manifestAck(digest: "sha256:" + String(repeating: "c", count: 64)),
        .query, .error(code: "TRANSFER_FAILED"),
    ]
    let agentFrames = frames.compactMap { try? TransferAgentCodec.encode($0) }
    func framed(_ type: UInt8, _ body: Data) -> Data {
        var length = UInt32(body.count + 1).bigEndian
        return Data(bytes: &length, count: 4) + Data([type]) + body
    }
    let key = SymmetricKey(data: FuzzTargets.fixedKey)
    let logCursor = LogCursor(v: 1, uid: 501, vm: "vm-1", run: "run-1", source: "stdout",
                              streams: ["stdout": LogCursor.Position(id: "s1", next: 10)])
    let binding = GuestSecretBinding(vmID: "vm-1", runID: "run-1", specGeneration: 3)
    let material = GuestSecretMaterial([
        (GuestSecretReference(name: "token", target: .environment(variable: "API_KEY")), Array("secret".utf8)),
        (GuestSecretReference(name: "file", target: .file(destination: "/run/secrets/a")), Array("value".utf8)),
    ])
    let server: [WorkerStreamServerFrame] = [
        .output(ExecutionOutputFrame(sequence: 1, channel: .stdout, bytes: Data("out".utf8))),
        .gap(from: 1, through: 9), .acknowledgement(1),
    ]
    let client: [WorkerStreamClientCommand] = [.poll, .input(Data("in".utf8)), .stdinEOF,
                                               .resize(columns: 80, rows: 24), .detach]
    let digest = "sha256:" + String(repeating: "d", count: 64)

    return [
        "strict-json-document": json, "strict-json-api": json, "foundation-json": json,
        "configuration": [try fixture("configuration/valid/daemon.json"), try fixture("configuration/valid/vm.json"),
                          try fixture("configuration/invalid/duplicate-key.json"),
                          try fixture("configuration/invalid/inline-secret.json")],
        "vm-spec": [try fixture("configuration/valid/vm.json"), try fixture("configuration/valid/vm-defaults.json"),
                    try fixture("api/valid/vm-create.json"), try fixture("api/valid/vm-create-publish.json"),
                    try fixture("api/invalid/peer-grant.json"), try fixture("api/invalid/publish-hostname.json")],
        "execution-request": [try fixture("api/valid/execution.json"), try fixture("api/invalid/execution-missing-run.json")]
            + utf8("{\"runId\":\"r\",\"arguments\":[\"/bin/sh\"],\"environment\":{\"A\":\"b\"},\"timeoutSeconds\":5}"),
        "worker-stream-control": utf8("{\"type\":\"stdin_eof\"}", "{\"type\":\"detach\"}",
                                      "{\"type\":\"resize\",\"columns\":80,\"rows\":24}", "{\"type\":\"signal\",\"signal\":\"INT\"}"),
        "transfer-metadata": frames.compactMap { try? $0.encodedMetadata() },
        "transfer-content": frames.compactMap { $0.encodedContent() },
        "api-cursor": [Data(try CursorCodec(keyData: FuzzTargets.fixedKey).encode(PageCursor(lastID: "vm-9", limit: 50)).utf8)]
            + utf8("", "AAAA", "not-base64!!"),
        "logs-cursor": [Data(LogCursorCodec(key: key).encode(logCursor).utf8)] + utf8("", "AAAA"),
        "events-cursor": [Data(EventCursorCodec(key: key).encode(uid: 501, after: 42).utf8)] + utf8("", "AAAA"),
        "oci-reference": utf8("docker.io/library/alpine:3", "alpine", "ghcr.io/o/r@" + digest,
                              "localhost:5000/a/b:tag@" + digest, "UPPER/case", "a//b", ":tag"),
        "network-ready-listeners": utf8("[{\"protocol\":\"tcp\",\"scope\":\"loopback\",\"hostAddress\":\"127.0.0.1\",\"hostPort\":8080,\"guestPort\":80},"
                                        + "{\"protocol\":\"udp\",\"scope\":\"loopback\",\"hostAddress\":\"127.0.0.1\",\"hostPort\":40000,\"guestPort\":53}]",
                                        "[]", "null", "[{}]"),
        "network-events": utf8(
            [#"{"schemaVersion":1,"runId":"run-fuzz","sequence":1,"kind":"ready","routeRevision":1,"detail":{"published":[{"protocol":"tcp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":8080,"guestPort":80},{"protocol":"udp","scope":"loopback","hostAddress":"127.0.0.1","hostPort":40000,"guestPort":53}]}}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":2,"kind":"flow-open","routeRevision":1}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":3,"kind":"flow-open","routeRevision":1}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":4,"kind":"flow-close","routeRevision":1}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":5,"kind":"frame-denied","routeRevision":1,"detail":{}}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":6,"kind":"suspended","routeRevision":1}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":7,"kind":"resumed","routeRevision":2}"#,
             #"{"schemaVersion":1,"runId":"run-fuzz","sequence":8,"kind":"closed","routeRevision":2,"detail":{"reason":"error","error":"x"}}"#,
            ].joined(separator: "\n"),
            #"{"schemaVersion":1,"runId":"run-fuzz","sequence":2,"kind":"flow-open","routeRevision":1}"#,
            #"{"schemaVersion":1,"runId":"other","sequence":1,"kind":"ready","routeRevision":1}"#,
            // W08D3: denial details as the contract writer sends them, and broken ones.
            #"{"schemaVersion":1,"runId":"run-fuzz","sequence":1,"kind":"frame-denied","routeRevision":1,"detail":{"originalKind":"dial-decision","reason":"prohibited-prefix","protocol":"tcp","port":22,"finalAddress":"10.0.0.1"}}"#,
            #"{"schemaVersion":1,"runId":"run-fuzz","sequence":1,"kind":"frame-denied","routeRevision":1,"detail":{"originalKind":"dns-decision","reason":"internet-disabled","name":"evil.example"}}"#,
            #"{"schemaVersion":1,"runId":"run-fuzz","sequence":1,"kind":"frame-denied","routeRevision":1,"detail":{"reason":"BAD\u001b","protocol":true,"port":70000}}"#,
            // One flow-open past maxFlows (2): the third must be refused.
            (2...4).map { #"{"schemaVersion":1,"runId":"run-fuzz","sequence":\#($0 - 1),"kind":"flow-open","routeRevision":1}"# }
                .joined(separator: "\n")),
        "ipv4": utf8("192.168.64.1", "0.0.0.0", "255.255.255.255", "1.2.3", "01.2.3.4", "1.2.3.4.5"),
        "transfer-agent-codec": agentFrames,
        "transfer-agent-framing": agentFrames.map { Data([7]) + framed(1, $0) }
            + [Data([0]) + agentFrames.map { framed(2, $0) }.reduce(Data(), +)],
        "transfer-receiver": [agentFrames.prefix(5).reduce(Data()) { $0.isEmpty ? $1 : $0 + Data([0xFF, 0xFE]) + $1 }],
        "transfer-path": utf8("a/b/c", "a/../b", "/abs", "a\u{0}../x", "dir/link\u{0}file.txt", "x/" + String(repeating: "y", count: 300)),
        "guest-result": utf8("v1 exit 0\n", "v1 exit 255\n", "v1 signal 9\n", "v1 exit -1\n", "v2 exit 0\n"),
        "transfer-committed": utf8("v1 committed " + digest + "\n", "v1 committed sha256:zz\n"),
        "execution-log-frame": [Data([0, 1]) + Data("stdout".utf8), Data([1]) + Data("{\"type\":\"gap\",\"from\":1,\"through\":2}".utf8),
                                Data([3]) + Data("{\"channels\":[\"stdout\",\"stderr\"]}".utf8)],
        "log-record": [LogRecordCodec.encode(channel: .stdout, sequence: 1, payload: Data("line\n".utf8)),
                       LogRecordCodec.encode(channel: .pty, sequence: 2, payload: Data([0x1b, 0x5b]))],
        "guest-secret-bundle": [Data(try GuestSecretBundleCodec.encode(material, binding: binding))],
        "registry-challenge": utf8("Bearer realm=\"https://auth.example/token\",service=\"registry.example\",scope=\"repository:a/b:pull\"",
                                   "Basic realm=\"x\"", "Bearer realm=", "Bearer realm=\"a\",realm=\"b\""),
        "runtime-manifest": [try fixture("manifests/valid/runtime-lean.json"), try fixture("manifests/valid/runtime-full.json"),
                             try fixture("manifests/invalid/conflated-protocol.json")],
        "runtime-signature": utf8("{\"keyId\":\"koala-release-1\",\"signature\":\"AAAA\",\"payloadSha256\":\"" + String(repeating: "a", count: 64) + "\"}"),
        "catalog-entry": [try fixture("manifests/valid/catalog-lean.json"), try fixture("manifests/valid/catalog-full.json")],
        "install-manifest": utf8("{\"schemaVersion\":1,\"version\":\"0.1.0\",\"files\":{\"bin/koala\":\"" + String(repeating: "a", count: 64)
                                 + "\"},\"runtime\":{\"reference\":\"ghcr.io/o/r@" + digest + "\"},\"trust\":{\"k\":\"AAAA\"}}"),
        "release-signature": utf8("{\"keyId\":\"koala-release-1\",\"signature\":\"AAAA\"}\u{0}payload"),
        "worker-stream-server": server.compactMap { try? WorkerStreamFrameCodec.encodeServer($0) },
        "worker-stream-client": client.map { WorkerStreamFrameCodec.encodeClient($0) },
        // S02A2C: the broker and agent templates, with one deeply nested input each.
        "broker-json": json + [deep],
        "broker-body": utf8(#"{"model":"model-a","messages":[{"role":"user","content":"hi"}]}"#, #"{"model":"model-b"}"#,
                            #"{"model":"model-a","model":"model-b"}"#, #"{"model":7}"#, "{}", "[]", "")
            + [Data(("{\"model\":" + String(repeating: "[", count: 30_000) + String(repeating: "]", count: 30_000) + "}").utf8)],
        "broker-policy": [Data(FuzzTargets.brokerPolicyJSON.utf8), deep] + utf8("{}", #"{"version":1}"#),
        "broker-policy-template": try repositoryFiles("Configuration/broker-templates", suffix: ".json") + [deep],
        "template-index": [templateIndex, templateEnvelope, deep],
        "vm-template": try repositoryFiles("examples", suffix: "template.json") + [deep],
    ]
}

/// 30,000 levels of nesting (60 KB): Foundation's parser crashed at about
/// 4,000 (S02A2), so each S02A2C target refuses it before parsing.
private let deep = Data((String(repeating: "[", count: 30_000) + String(repeating: "]", count: 30_000)).utf8)

private let templateIndex = Data(#"{"schemaVersion":1,"serial":7,"templates":[{"kind":"vm","name":"hermes","path":"templates/vm/hermes.json","sha256":"\#(String(repeating: "a", count: 64))","version":2}]}"#.utf8)
private let templateEnvelope = Data(#"{"algorithm":"ed25519","keyId":"koala-release-1","payloadSHA256":"\#(String(repeating: "a", count: 64))","schemaVersion":1,"signatureBase64":"AAAA"}"#.utf8)

/// Every file under `directory` whose name ends in `suffix`, recursively.
private func repositoryFiles(_ directory: String, suffix: String) throws -> [Data] {
    let base = FuzzRepository.root.appendingPathComponent(directory)
    let paths = (FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? [])
        .filter { $0.hasSuffix(suffix) }.sorted()
    return try paths.map { try Data(contentsOf: base.appendingPathComponent($0)) }
}
