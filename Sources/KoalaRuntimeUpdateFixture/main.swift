import CryptoKit
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaCore
import KoalaRuntimeBundle
import KoalaRuntimeUpdate

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct FixtureReport: Codable {
    let vmID: String
    let currentDigest: String
    let targetDigest: String
    let rejectedDigest: String
    let publicKeyBase64: String
    let acceptedOperationID: String
    let acceptedPinBlockedDeletion: Bool
    let recovery: [RuntimeUpdateRecoveryResult]
    let replayedOriginalOperation: Bool
    let rejectedErrorCode: String?
    let rollbackOperationID: String
    let finalGeneration: Int64
    let finalRuntimeDigest: String
    let finalState: String
}

private struct TransactionRecoveryReport: Codable {
    let operationState: String
    let generation: Int64
    let runtimeDigest: String
}

private let transactionVMID = "vm-transaction"
private let transactionOperationID = "update-transaction"
private let transactionCurrent = "sha256:" + String(repeating: "a", count: 64)
private let transactionTarget = "sha256:" + String(repeating: "b", count: 64)
private let transactionCreatedAt = "2027-01-15T08:00:00.000Z"
private let transactionCompletedAt = "2027-01-15T08:01:00.000Z"
private let transactionExpiresAt = "2027-01-16T08:01:00.000Z"

private final class BundleWriter {
    let root: URL
    let keyID = "c10b-evidence-key"
    let privateKey = Curve25519.Signing.PrivateKey()

    init(root: URL) throws {
        self.root = root
        try directory(root)
        try directory(root.appendingPathComponent("bundles"))
        try directory(root.appendingPathComponent("bundles/sha256"))
    }

    var trust: RuntimeTrustStore {
        get throws {
            try RuntimeTrustStore(keys: [
                keyID: privateKey.publicKey.rawRepresentation,
            ])
        }
    }

    func make(_ character: Character, builder: String = "builder-v1") throws -> String {
        let digest = "sha256:" + String(repeating: character, count: 64)
        let bundle = root.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))")
        try directory(bundle)
        try directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try directory(blobs)
        var artifacts: [RuntimeArtifactDescriptor] = []
        for (index, role) in ["kernel", "init-filesystem", "base-filesystem"].enumerated() {
            let data = Data("\(character)-\(index)-\(role)".utf8)
            let hash = sha256(data)
            try file(blobs.appendingPathComponent(hash), data)
            artifacts.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: Int64(data.count)))
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest, profileFamily: .lean,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0),
                maximum: .init(major: 1, minor: 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: String(repeating: "a", count: 40),
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: artifacts, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: builder)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try file(bundle.appendingPathComponent("manifest.json"), manifestData)
        try file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: sha256(manifestData),
                signatureBase64: try privateKey.signature(for: manifestData)
                    .base64EncodedString())))
        return digest
    }

    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeBundleError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func body(_ digest: String, rollback: Bool = false) -> Data {
    Data(("{\"bundleDigest\":\"\(digest)\"" +
          (rollback ? ",\"rollback\":true}" : "}")).utf8)
}

private func vmSpec(_ digest: String) -> Data {
    Data((
        "{\"image\":{\"kind\":\"oci\",\"platform\":\"linux/arm64\"," +
        "\"reference\":\"alpine:3.22\"},\"labels\":{\"evidence\":\"c10b\"}," +
        "\"mode\":\"environment\",\"name\":\"c10b-evidence\"," +
        "\"profile\":\"lean\",\"runtime\":{\"bundleDigest\":\"\(digest)\"}}"
    ).utf8)
}

private func transactionState(_ root: URL, fault: StoreFaultPoint? = nil) throws -> StateStore {
    try StateStore(
        root: root.appendingPathComponent("state"), managerID: "c10b-transaction",
        testing: StateStoreTestingOptions(faultPoint: fault))
}

private func transactionRequest() -> RuntimeUpdateRequest {
    RuntimeUpdateRequest(
        operationID: transactionOperationID, vmID: transactionVMID,
        expectedGeneration: 1, targetRuntimeDigest: transactionTarget,
        rollback: false, createdAt: transactionCreatedAt)
}

private func prepareTransaction(root: URL, stage: String) async throws {
    guard stage == "accept" || stage == "commit" else {
        throw RuntimeUpdateError.invalidRequest
    }
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let state = try transactionState(root)
    for digest in [transactionCurrent, transactionTarget] {
        try await state.recordArtifact(ArtifactRecord(
            digest: digest, kind: "runtime-bundle",
            relativePath: "transaction/\(digest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: transactionCreatedAt))
    }
    _ = try await state.createVM(VMCreation(
        id: transactionVMID, name: "transaction", mode: .environment,
        cleanupPolicy: .retain, normalizedSpec: vmSpec(transactionCurrent),
        imageDigest: "sha256:" + String(repeating: "e", count: 64),
        runtimeDigest: transactionCurrent, profileID: "lean-v1",
        operationID: "create-transaction", createdAt: transactionCreatedAt))
    _ = try await state.completeCreation(
        vmID: transactionVMID, operationID: "create-transaction",
        completedAt: transactionCreatedAt)
    if stage == "commit" {
        _ = try await state.beginRuntimeUpdate(transactionRequest())
    }
}

private func crashTransaction(root: URL, stage: String, phase: String) async throws {
    let point: StoreFaultPoint
    switch (stage, phase) {
    case ("accept", "before"):
        point = .afterRuntimeUpdateAcceptanceRowsBeforeCommit
    case ("accept", "after"):
        point = .afterRuntimeUpdateAcceptanceCommit
    case ("commit", "before"):
        point = .afterRuntimeUpdateCommitRowsBeforeCommit
    case ("commit", "after"):
        point = .afterRuntimeUpdateCommitCommit
    default:
        throw RuntimeUpdateError.invalidRequest
    }
    let state = try transactionState(root, fault: point)
    if stage == "accept" {
        _ = try await state.beginRuntimeUpdate(transactionRequest())
    } else {
        _ = try await state.commitRuntimeUpdate(
            operationID: transactionOperationID, completedAt: transactionCompletedAt,
            idempotencyExpiresAt: transactionExpiresAt)
    }
    throw RuntimeUpdateError.invalidRequest
}

private func recoverTransaction(root: URL) async throws -> TransactionRecoveryReport {
    let state = try transactionState(root)
    var operation = try? await state.operation(id: transactionOperationID)
    if operation == nil {
        _ = try await state.beginRuntimeUpdate(transactionRequest())
        operation = try await state.operation(id: transactionOperationID)
    }
    if let operation, [OperationState.pending, .running].contains(operation.state) {
        _ = try await state.commitRuntimeUpdate(
            operationID: transactionOperationID, completedAt: transactionCompletedAt,
            idempotencyExpiresAt: transactionExpiresAt)
    }
    let finalOperation = try await state.operation(id: transactionOperationID)
    let spec = try await state.currentSpec(vmID: transactionVMID)
    return TransactionRecoveryReport(
        operationState: finalOperation.state.rawValue,
        generation: spec.generation, runtimeDigest: spec.runtimeDigest)
}

private func run(root: URL) async throws -> FixtureReport {
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let writer = try BundleWriter(root: root.appendingPathComponent("runtime"))
    let current = try writer.make("a")
    let target = try writer.make("b")
    let rejected = try writer.make("c", builder: "incompatible-builder")
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for digest in [current, target, rejected] {
        try await state.recordArtifact(ArtifactRecord(
            digest: digest, kind: "runtime-bundle",
            relativePath: "runtime/bundles/sha256/\(digest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: timestamp(now)))
    }
    let vmID = "vm-c10b"
    _ = try await state.createVM(VMCreation(
        id: vmID, name: "c10b-evidence", mode: .environment,
        cleanupPolicy: .retain, normalizedSpec: vmSpec(current),
        imageDigest: "sha256:" + String(repeating: "e", count: 64),
        runtimeDigest: current, profileID: "lean-v1",
        operationID: "create-c10b", createdAt: timestamp(now)))
    _ = try await state.completeCreation(
        vmID: vmID, operationID: "create-c10b", completedAt: timestamp(now))
    let bundles = try RuntimeBundleStore(root: writer.root, trustStore: writer.trust)
    let catalog = RuntimeHostCapabilityCatalog(values: [
        "lean-v1": RuntimeHostCapabilities(profileFamily: .lean),
    ])
    let initial = RuntimeUpdateService(
        state: state, bundles: bundles, capabilities: catalog)
    let etag1 = RuntimeUpdateETag.value(vmID: vmID, generation: 1)
    let accepted = try await initial.accept(
        vmID: vmID, input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: etag1, idempotencyKey: "c10b-update-key",
        canonicalRequest: body(target), operationID: "update-c10b", now: now)
    let blocked = !(try await state.deleteArtifactIfUnreferenced(digest: target))

    let replacement = RuntimeUpdateService(
        state: state, bundles: bundles, capabilities: catalog)
    let recovery = await replacement.recover(now: now)
    let replay = try await replacement.accept(
        vmID: vmID, input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: etag1, idempotencyKey: "c10b-update-key",
        canonicalRequest: body(target), operationID: "ignored", now: now)
    let rejectedReceipt = try await replacement.accept(
        vmID: vmID, input: RuntimeUpdateInput(bundleDigest: rejected),
        ifMatch: RuntimeUpdateETag.value(vmID: vmID, generation: 2),
        idempotencyKey: nil, canonicalRequest: body(rejected),
        operationID: "reject-c10b", now: now)
    let rejectedResult = try await replacement.resume(
        operationID: rejectedReceipt.operationId, now: now)
    let rollback = try await replacement.accept(
        vmID: vmID, input: RuntimeUpdateInput(bundleDigest: current, rollback: true),
        ifMatch: RuntimeUpdateETag.value(vmID: vmID, generation: 2),
        idempotencyKey: "c10b-rollback-key",
        canonicalRequest: body(current, rollback: true),
        operationID: "rollback-c10b", now: now)
    _ = try await replacement.resume(operationID: rollback.operationId, now: now)
    let finalSpec = try await state.currentSpec(vmID: vmID)
    let finalVM = try await state.vm(id: vmID)
    return FixtureReport(
        vmID: vmID, currentDigest: current, targetDigest: target,
        rejectedDigest: rejected,
        publicKeyBase64: writer.privateKey.publicKey.rawRepresentation.base64EncodedString(),
        acceptedOperationID: accepted.operationId,
        acceptedPinBlockedDeletion: blocked,
        recovery: recovery,
        replayedOriginalOperation: replay.replayed && replay.operationId == accepted.operationId,
        rejectedErrorCode: rejectedResult.errorCode,
        rollbackOperationID: rollback.operationId,
        finalGeneration: finalSpec.generation,
        finalRuntimeDigest: finalSpec.runtimeDigest,
        finalState: finalVM.observedState.rawValue)
}

@main struct KoalaRuntimeUpdateFixture {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            switch (arguments.first, arguments.count) {
            case ("--root", 2):
                let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
                    .standardizedFileURL
                let report = try await run(root: root)
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(
                    to: root.appendingPathComponent("report.json"),
                    options: .withoutOverwriting)
                FileHandle.standardOutput.write(data)
            case ("--prepare-transaction", 3):
                try await prepareTransaction(
                    root: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    stage: arguments[2])
            case ("--crash-transaction", 4):
                try await crashTransaction(
                    root: URL(fileURLWithPath: arguments[1], isDirectory: true),
                    stage: arguments[2], phase: arguments[3])
            case ("--recover-transaction", 2):
                let report = try await recoverTransaction(
                    root: URL(fileURLWithPath: arguments[1], isDirectory: true))
                var data = try encoder.encode(report); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            default:
                throw RuntimeUpdateError.invalidRequest
            }
        } catch {
            FileHandle.standardError.write(Data("koala-runtime-update-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
