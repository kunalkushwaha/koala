import Crypto
import Foundation
import KoalaSystem
import KoalaAPI
@_spi(Testing) import KoalaCore
import KoalaRelease
import KoalaRuntimeBundle
@testable import KoalaRuntimeUpdate
import Testing

private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private final class UpdateFixture: @unchecked Sendable {
    let root: URL
    let bundleRoot: URL
    let state: StateStore
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "c10b-key"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c10b-\(UUID().uuidString.lowercased())")
        bundleRoot = root.appendingPathComponent("runtime")
        try Self.directory(root)
        try Self.directory(bundleRoot)
        try Self.directory(bundleRoot.appendingPathComponent("bundles"))
        try Self.directory(bundleRoot.appendingPathComponent("bundles/sha256"))
        state = try StateStore(root: root.appendingPathComponent("state"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func store() throws -> RuntimeBundleStore {
        try RuntimeBundleStore(
            root: bundleRoot,
            trustStore: RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]))
    }

    func service() throws -> RuntimeUpdateService {
        RuntimeUpdateService(
            state: state, bundles: try store(),
            capabilities: RuntimeHostCapabilityCatalog(values: [
                "lean-v1": RuntimeHostCapabilities(profileFamily: .lean),
            ]))
    }

    @discardableResult
    func bundle(_ character: Character, builder: String = "builder-v1",
                deviceProfileMajor: Int64 = HostPlatform.deviceProfileMajor) throws -> String {
        let digest = "sha256:" + String(repeating: character, count: 64)
        let bundle = bundleRoot.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))")
        try Self.directory(bundle)
        try Self.directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(blobs)
        var artifacts: [RuntimeArtifactDescriptor] = []
        for (index, role) in ["kernel", "init-filesystem", "base-filesystem"].enumerated() {
            let data = Data("\(character)-\(index)-\(role)".utf8)
            let hash = Self.sha256(data)
            try Self.file(blobs.appendingPathComponent(hash), data)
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
            deviceProfileMajor: deviceProfileMajor,
            artifacts: artifacts, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: HostPlatform.workerMechanism, requiresProfileDigest: true),
            filesystemBuilder: builder)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), manifestData)
        let envelope = SignatureEnvelope(
            keyId: keyID, payloadSHA256: Self.sha256(manifestData),
            signatureBase64: try key.signature(for: manifestData).base64EncodedString())
        try Self.file(
            bundle.appendingPathComponent("signature.json"), try encoder.encode(envelope))
        return digest
    }

    func register(_ digest: String) async throws {
        try await state.recordArtifact(ArtifactRecord(
            digest: digest, kind: "runtime-bundle",
            relativePath: "runtime/bundles/sha256/\(digest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: timestamp(fixedDate)))
    }

    func replaceSignatureWithInvalidSignature(_ digest: String) throws {
        let url = bundleRoot.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))/signature.json")
        let manifest = try Data(contentsOf: bundleRoot.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))/manifest.json"))
        try FileManager.default.removeItem(at: url)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Self.file(url, try encoder.encode(SignatureEnvelope(
            keyId: keyID, payloadSHA256: Self.sha256(manifest),
            signatureBase64: Data(repeating: 0, count: 64).base64EncodedString())))
    }

    func replaceManifestWithCorruption(_ digest: String) throws {
        let url = bundleRoot.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))/manifest.json")
        try FileManager.default.removeItem(at: url)
        try Self.file(url, Data("{}".utf8))
    }

    func createVM(current: String, id: String = "vm-1") async throws {
        let operation = "create-\(id)"
        _ = try await state.createVM(VMCreation(
            id: id, name: id, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: spec(id: id, digest: current),
            imageDigest: "sha256:" + String(repeating: "e", count: 64),
            runtimeDigest: current, profileID: "lean-v1",
            operationID: operation, createdAt: timestamp(fixedDate)))
        _ = try await state.completeCreation(
            vmID: id, operationID: operation, completedAt: timestamp(fixedDate))
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeBundleError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func request(_ digest: String, rollback: Bool = false) -> Data {
    let suffix = rollback ? ",\"rollback\":true" : ""
    return Data("{\"bundleDigest\":\"\(digest)\"\(suffix)}".utf8)
}

private func spec(id: String, digest: String) -> Data {
    Data((
        "{\"image\":{\"kind\":\"oci\",\"platform\":\"\(HostPlatform.guest)\"," +
        "\"reference\":\"alpine\"},\"labels\":{\"kept\":\"yes\"}," +
        "\"mode\":\"environment\",\"name\":\"\(id)\"," +
        "\"profile\":\"lean\",\"runtime\":{\"bundleDigest\":\"\(digest)\"}}"
    ).utf8)
}

private enum AcceptanceOutcome: Equatable, Sendable {
    case accepted(String)
    case rejected(String)
}

private func acceptanceOutcome(
    service: RuntimeUpdateService, target: String, operationID: String
) async -> AcceptanceOutcome {
    do {
        let receipt = try await service.accept(
            vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: target),
            ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
            idempotencyKey: nil, canonicalRequest: request(target),
            operationID: operationID, now: fixedDate)
        return .accepted(receipt.operationId)
    } catch {
        return .rejected(RuntimeUpdateService.publicCode(error))
    }
}

@Test func updatePinsCommitsOneGenerationAndReplaysOriginalReceipt() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let target = try fixture.bundle("b")
    let other = try fixture.bundle("c")
    try await fixture.register(current); try await fixture.register(target)
    try await fixture.register(other)
    try await fixture.createVM(current: current)
    // W01F: the VM's prepared image must follow the new generation.
    let prepared = "sha256:" + String(repeating: "7", count: 64)
    try await fixture.state.recordArtifact(ArtifactRecord(
        digest: prepared, kind: "prepared-ext4", relativePath: "prepared/blobs/sha256/\(prepared.dropFirst(7))",
        logicalBytes: 1, verifiedAt: "2027-01-01T00:00:00.000Z"))
    try await fixture.state.addArtifactReference(digest: prepared, ownerKind: .vmSpec, ownerID: "vm-1:1")
    let service = try fixture.service()
    let etag = RuntimeUpdateETag.value(vmID: "vm-1", generation: 1)
    let body = request(target)
    let receipt = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: etag, idempotencyKey: "update-key", canonicalRequest: body,
        operationID: "update-1", now: fixedDate)
    #expect(receipt.state == "pending")
    #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: target) == false)
    let outcome = try await service.resume(operationID: receipt.operationId, now: fixedDate)
    #expect(outcome.state == "succeeded")
    let updated = try await fixture.state.currentSpec(vmID: "vm-1")
    #expect(updated.generation == 2)
    #expect(updated.runtimeDigest == target)
    #expect(updated.imageDigest == "sha256:" + String(repeating: "e", count: 64))
    #expect(updated.profileID == "lean-v1")
    #expect(updated.normalizedJSON.contains("\"kept\":\"yes\""))
    #expect(updated.normalizedJSON.contains(target))
    #expect(try await fixture.state.artifactReferences(ownerKind: .vmSpec, ownerID: "vm-1:2")
        .contains { $0.digest == prepared && $0.kind == "prepared-ext4" }, "the prepared image follows generation 2")
    let replay = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: etag, idempotencyKey: "update-key", canonicalRequest: body,
        operationID: "ignored", now: fixedDate)
    #expect(replay.operationId == "update-1")
    #expect(replay.state == "succeeded")
    #expect(replay.replayed)
    await #expect(throws: StateStoreError.idempotencyConflict) {
        try await service.accept(
            vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: other),
            ifMatch: etag, idempotencyKey: "update-key", canonicalRequest: request(other),
            operationID: "conflict", now: fixedDate)
    }
    #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: current) == false)
    #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: target) == false)
}

@Test func concurrentSelectionsAcceptExactlyOnePinnedIntent() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let firstTarget = try fixture.bundle("b")
    let secondTarget = try fixture.bundle("c")
    for digest in [current, firstTarget, secondTarget] {
        try await fixture.register(digest)
    }
    try await fixture.createVM(current: current)
    let service = try fixture.service()
    async let first = acceptanceOutcome(
        service: service, target: firstTarget, operationID: "race-first")
    async let second = acceptanceOutcome(
        service: service, target: secondTarget, operationID: "race-second")
    let outcomes = await [first, second]
    #expect(outcomes.filter {
        if case .accepted = $0 { return true }; return false
    }.count == 1)
    #expect(outcomes.filter { $0 == .rejected("INVALID_STATE") }.count == 1)
    let intents = try await fixture.state.runtimeUpdatesForRecovery()
    #expect(intents.count == 1)
    let acceptedTarget = try #require(intents.first?.targetRuntimeDigest)
    #expect(acceptedTarget == firstTarget || acceptedTarget == secondTarget)
    #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: acceptedTarget) == false)
}

@Test func incompatibleTargetFailsWithoutSpecMutationAndDropsTemporaryPin() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let incompatible = try fixture.bundle("c", builder: "builder-v2")
    try await fixture.register(current); try await fixture.register(incompatible)
    try await fixture.createVM(current: current)
    let service = try fixture.service()
    let receipt = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: incompatible),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
        idempotencyKey: nil, canonicalRequest: request(incompatible),
        operationID: "incompatible", now: fixedDate)
    let outcome = try await service.resume(operationID: receipt.operationId, now: fixedDate)
    #expect(outcome.state == "failed")
    #expect(outcome.errorCode == "RUNTIME_INCOMPATIBLE")
    #expect(try await fixture.state.currentSpec(vmID: "vm-1").generation == 1)
    #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: incompatible))
}

/// L05B: a bundle for another host's device profile (VZ on Linux, Cloud
/// Hypervisor on a Mac) is refused as incompatible, before any change.
@Test func aTargetForAnotherHostsDeviceProfileIsIncompatible() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let other = try fixture.bundle("c", deviceProfileMajor: HostPlatform.deviceProfileMajor == 1 ? 2 : 1)
    try await fixture.register(current); try await fixture.register(other)
    try await fixture.createVM(current: current)
    let service = try fixture.service()
    let receipt = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: other),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
        idempotencyKey: nil, canonicalRequest: request(other),
        operationID: "other-host", now: fixedDate)
    let outcome = try await service.resume(operationID: receipt.operationId, now: fixedDate)
    #expect(outcome.state == "failed")
    #expect(outcome.errorCode == "RUNTIME_INCOMPATIBLE")
    #expect(try await fixture.state.currentSpec(vmID: "vm-1").generation == 1)
}

@Test func untrustedAndCorruptTargetsFailWithStableCodesBeforeMutation() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let untrusted = try fixture.bundle("d")
    let corrupt = try fixture.bundle("f")
    for digest in [current, untrusted, corrupt] { try await fixture.register(digest) }
    try fixture.replaceSignatureWithInvalidSignature(untrusted)
    try fixture.replaceManifestWithCorruption(corrupt)
    try await fixture.createVM(current: current)
    let service = try fixture.service()
    for (index, item) in [(untrusted, "RUNTIME_UNTRUSTED"),
                          (corrupt, "RUNTIME_CORRUPT")].enumerated() {
        let receipt = try await service.accept(
            vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: item.0),
            ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
            idempotencyKey: nil, canonicalRequest: request(item.0),
            operationID: "rejected-\(index)", now: fixedDate)
        let outcome = try await service.resume(operationID: receipt.operationId, now: fixedDate)
        #expect(outcome.state == "failed")
        #expect(outcome.errorCode == item.1)
        #expect(try await fixture.state.deleteArtifactIfUnreferenced(digest: item.0))
    }
    #expect(try await fixture.state.currentSpec(vmID: "vm-1").generation == 1)
}

@Test func rollbackRequiresHistoryAndCreatesAnotherImmutableGeneration() async throws {
    let fixture = try UpdateFixture()
    let first = try fixture.bundle("a")
    let second = try fixture.bundle("b")
    let neverSelected = try fixture.bundle("c")
    for digest in [first, second, neverSelected] { try await fixture.register(digest) }
    try await fixture.createVM(current: first)
    let service = try fixture.service()
    let forward = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: second),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
        idempotencyKey: nil, canonicalRequest: request(second),
        operationID: "forward", now: fixedDate)
    _ = try await service.resume(operationID: forward.operationId, now: fixedDate)
    let rollbackBody = request(first, rollback: true)
    let rollback = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: first, rollback: true),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 2),
        idempotencyKey: nil, canonicalRequest: rollbackBody,
        operationID: "rollback", now: fixedDate)
    _ = try await service.resume(operationID: rollback.operationId, now: fixedDate)
    let selected = try await fixture.state.currentSpec(vmID: "vm-1")
    #expect(selected.generation == 3)
    #expect(selected.runtimeDigest == first)
    await #expect(throws: StateStoreError.rollbackNotRetained) {
        try await service.accept(
            vmID: "vm-1",
            input: RuntimeUpdateInput(bundleDigest: neverSelected, rollback: true),
            ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 3),
            idempotencyKey: nil, canonicalRequest: request(neverSelected, rollback: true),
            operationID: "invalid-rollback", now: fixedDate)
    }
}

@Test func recoveryResumesAcceptedIntentAndLiveStateFailsClosed() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let target = try fixture.bundle("b")
    try await fixture.register(current); try await fixture.register(target)
    try await fixture.createVM(current: current)
    let firstService = try fixture.service()
    _ = try await firstService.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
        idempotencyKey: "recover-key", canonicalRequest: request(target),
        operationID: "recover-update", now: fixedDate)
    let recovered = await (try fixture.service()).recover(now: fixedDate)
    #expect(recovered == [RuntimeUpdateRecoveryResult(
        operationId: "recover-update", state: "succeeded", errorCode: nil)])

    let third = try fixture.bundle("c")
    try await fixture.register(third)
    _ = try await fixture.state.beginRun(RunCreation(
        id: "run-live", vmID: "vm-1", operationID: "start-live",
        ownerInstanceID: "worker-live", createdAt: timestamp(fixedDate),
        leases: [], reservations: []))
    do {
        _ = try await firstService.accept(
            vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: third),
            ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 2),
            idempotencyKey: nil, canonicalRequest: request(third),
            operationID: "live-update", now: fixedDate)
        Issue.record("live VM accepted a runtime update")
    } catch StateStoreError.invalidState(let state) {
        #expect(state == VMObservedState.starting.rawValue)
    } catch {
        Issue.record("live VM returned the wrong failure: \(error)")
    }
}

@Test func safelyTerminatedFailedVMUpdatesToStoppedAndRetainsRunEvidence() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let target = try fixture.bundle("b")
    try await fixture.register(current); try await fixture.register(target)
    try await fixture.createVM(current: current)
    _ = try await fixture.state.beginRun(RunCreation(
        id: "failed-run", vmID: "vm-1", operationID: "failed-start",
        ownerInstanceID: "failed-worker", createdAt: timestamp(fixedDate),
        leases: [], reservations: []))
    _ = try await fixture.state.beginStop(LifecycleOperationRequest(
        id: "failed-stop", vmID: "vm-1", runID: "failed-run",
        kind: "cancel-start", createdAt: timestamp(fixedDate)))
    _ = try await fixture.state.confirmLifecycleTermination(
        runID: "failed-run", ownerInstanceID: "failed-worker",
        at: timestamp(fixedDate), evidence: Data("{\"state\":\"failed\"}".utf8),
        operationID: "failed-stop", disposition: .failed,
        failureCode: "BOOT_FAILED")
    #expect(try await fixture.state.vm(id: "vm-1").observedState == .failed)
    let priorRun = try await fixture.state.run(id: "failed-run")
    #expect(priorRun.terminationConfirmedAt != nil)

    let service = try fixture.service()
    let receipt = try await service.accept(
        vmID: "vm-1", input: RuntimeUpdateInput(bundleDigest: target),
        ifMatch: RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
        idempotencyKey: nil, canonicalRequest: request(target),
        operationID: "failed-vm-update", now: fixedDate)
    _ = try await service.resume(operationID: receipt.operationId, now: fixedDate)
    #expect(try await fixture.state.vm(id: "vm-1").observedState == .stopped)
    #expect(try await fixture.state.currentSpec(vmID: "vm-1").generation == 2)
    #expect(try await fixture.state.run(id: "failed-run") == priorRun)
    #expect(try await fixture.state.operation(id: "failed-stop").errorCode == "BOOT_FAILED")
}

@Test func publicRouteEnforcesBodyETagAndReturnsDurableReceipt() async throws {
    let fixture = try UpdateFixture()
    let current = try fixture.bundle("a")
    let target = try fixture.bundle("b")
    try await fixture.register(current); try await fixture.register(target)
    try await fixture.createVM(current: current)
    let service = try fixture.service()
    let api = ControlAPI(
        operations: OperationService(store: fixture.state),
        system: SystemInformation(serverBuild: "test", maximumActiveConnections: 1),
        additionalRoutes: RuntimeUpdateRoutes.make(service: service))
    let missing = await api.router.route(APIRequest(
        method: "POST", path: "/v1/vms/vm-1/runtime-updates",
        headers: ["content-type": "application/json"], body: request(target)))
    #expect(missing.status == 412)
    let invalid = await api.router.route(APIRequest(
        method: "POST", path: "/v1/vms/vm-1/runtime-updates",
        headers: ["content-type": "application/json",
                  "if-match": RuntimeUpdateETag.value(vmID: "vm-1", generation: 1)],
        body: Data("{\"bundleDigest\":\"\(target)\",\"rollback\":null}".utf8)))
    #expect(invalid.status == 400)
    let stale = await api.router.route(APIRequest(
        method: "POST", path: "/v1/vms/vm-1/runtime-updates",
        headers: ["content-type": "application/json", "if-match": "\"stale\""],
        body: request(target)))
    #expect(stale.status == 412)
    let response = await api.router.route(APIRequest(
        method: "POST", path: "/v1/vms/vm-1/runtime-updates",
        headers: ["content-type": "application/json",
                  "if-match": RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
                  "idempotency-key": "route-key"],
        body: request(target)))
    #expect(response.status == 202)
    #expect(response.headers["Location"]?.hasPrefix("/v1/operations/") == true)
    let receipt = try JSONDecoder().decode(OperationReceipt.self, from: response.body)
    let equivalentReplay = await api.router.route(APIRequest(
        method: "POST", path: "/v1/vms/vm-1/runtime-updates",
        headers: ["content-type": "application/json",
                  "if-match": RuntimeUpdateETag.value(vmID: "vm-1", generation: 1),
                  "idempotency-key": "route-key"],
        body: Data("{ \"rollback\" : false, \"bundleDigest\" : \"\(target)\" }".utf8)))
    #expect(equivalentReplay.status == 202)
    let replayReceipt = try JSONDecoder().decode(
        OperationReceipt.self, from: equivalentReplay.body)
    #expect(replayReceipt.operationId == receipt.operationId)
    #expect(replayReceipt.replayed)
    for _ in 0..<100 {
        if try await fixture.state.operation(id: receipt.operationId).state == .succeeded { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await fixture.state.operation(id: receipt.operationId).state == .succeeded)
}

/// L05D (L05's AC3): two real signed releases, imported as the installer
/// imports them, then `runtime-update` forward and back for a lean and a full
/// VM. Runs only when KOALA_L05D_RELEASES names two release folders
/// ("FIRST:SECOND") and KOALA_L05D_TRUST their trust file.
@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_L05D_RELEASES"] != nil,
               "needs two signed releases (KOALA_L05D_RELEASES, KOALA_L05D_TRUST)"))
func twoSignedLinuxReleasesUpdateAndRollBack() async throws {
    let environment = ProcessInfo.processInfo.environment
    let releases = try #require(environment["KOALA_L05D_RELEASES"]).split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    #expect(releases.count == 2)
    let trust = try ReleaseTrust.load(URL(fileURLWithPath: try #require(environment["KOALA_L05D_TRUST"])))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l05d-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let artifacts = root.appendingPathComponent("runtime"), stateRoot = root.appendingPathComponent("state")
    var verified: [VerifiedRelease] = []
    for release in releases {
        _ = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: stateRoot)
        verified.append(try ReleaseVerifier.verify(release, trust: trust))
    }
    let (first, second) = (verified[0], verified[1])
    let firstFull = try #require(first.fullDigest), secondFull = try #require(second.fullDigest)
    #expect(first.leanDigest != second.leanDigest && firstFull != secondFull, "two different versions")

    let state = try StateStore(root: stateRoot)
    let bundles = try RuntimeBundleStore(root: artifacts, trustStore: RuntimeTrustStore(keys: trust))
    for digest in [first.leanDigest, second.leanDigest, firstFull, secondFull] {
        let manifest = try bundles.verify(digest: digest).manifest
        #expect(manifest.platform == HostPlatform.guest && manifest.deviceProfileMajor == HostPlatform.deviceProfileMajor
            && manifest.sandboxCompatibility.workerMechanism == HostPlatform.workerMechanism)
    }
    let service = RuntimeUpdateService(
        state: state, bundles: bundles,
        capabilities: RuntimeHostCapabilityCatalog(values: [
            "lean-v1": RuntimeHostCapabilities(profileFamily: .lean),
            "full-v1": RuntimeHostCapabilities(
                profileFamily: .full, additionalArtifactRoles: ["control-base-filesystem", "control-writable-template"]),
        ]))
    for (vm, profile, from, to) in [("vm-lean", "lean-v1", first.leanDigest, second.leanDigest),
                                    ("vm-full", "full-v1", firstFull, secondFull)] {
        let operation = "create-\(vm)"
        _ = try await state.createVM(VMCreation(
            id: vm, name: vm, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: spec(id: vm, digest: from),
            imageDigest: "sha256:" + String(repeating: "e", count: 64),
            runtimeDigest: from, profileID: profile,
            operationID: operation, createdAt: timestamp(fixedDate)))
        _ = try await state.completeCreation(vmID: vm, operationID: operation, completedAt: timestamp(fixedDate))

        let forward = try await service.accept(
            vmID: vm, input: RuntimeUpdateInput(bundleDigest: to),
            ifMatch: RuntimeUpdateETag.value(vmID: vm, generation: 1),
            idempotencyKey: nil, canonicalRequest: request(to), operationID: "\(vm)-forward", now: fixedDate)
        let updated = try await service.resume(operationID: forward.operationId, now: fixedDate)
        #expect(updated.state == "succeeded", "\(vm) update: \(updated)")
        #expect(try await state.currentSpec(vmID: vm).runtimeDigest == to)

        let back = try await service.accept(
            vmID: vm, input: RuntimeUpdateInput(bundleDigest: from, rollback: true),
            ifMatch: RuntimeUpdateETag.value(vmID: vm, generation: 2),
            idempotencyKey: nil, canonicalRequest: request(from, rollback: true),
            operationID: "\(vm)-rollback", now: fixedDate)
        let rolled = try await service.resume(operationID: back.operationId, now: fixedDate)
        #expect(rolled.state == "succeeded", "\(vm) rollback: \(rolled)")
        let selected = try await state.currentSpec(vmID: vm)
        #expect(selected.generation == 3 && selected.runtimeDigest == from)
    }
}
