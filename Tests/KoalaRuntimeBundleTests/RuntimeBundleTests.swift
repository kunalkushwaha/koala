import Crypto
import KoalaSystem
import Foundation
import Testing

/// L06G1: the contract fixtures are written for the Mac (linux/arm64, VZ's
/// device profile 1, seatbelt). This host reads them with its own guest
/// platform, device profile and worker mechanism (L05B); unchanged on a Mac.
private func hostData(contentsOf url: URL) throws -> Data {
    let data = try Data(contentsOf: url)
    return Data(String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest)
        .replacingOccurrences(of: "\"deviceProfileMajor\": 1", with: "\"deviceProfileMajor\": \(HostPlatform.deviceProfileMajor)")
        .replacingOccurrences(of: "seatbelt-per-run", with: HostPlatform.workerMechanism).utf8)
}
@testable import KoalaRuntimeBundle

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private final class BundleFixture {
    let root: URL
    let keyID = "task-key"
    let privateKey = Curve25519.Signing.PrivateKey()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c10a-\(UUID().uuidString.lowercased())")
        try directory(root)
        try directory(root.appendingPathComponent("bundles"))
        try directory(root.appendingPathComponent("bundles/sha256"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var trust: RuntimeTrustStore {
        get throws {
            try RuntimeTrustStore(keys: [
                keyID: privateKey.publicKey.rawRepresentation,
            ])
        }
    }

    func store(limits: RuntimeBundleLimits = .init()) throws -> RuntimeBundleStore {
        try RuntimeBundleStore(root: root, trustStore: trust, limits: limits)
    }

    func bundleURL(_ digest: String) -> URL {
        root.appendingPathComponent("bundles/sha256/\(digest.dropFirst(7))")
    }

    @discardableResult
    func makeBundle(
        character: Character,
        profile: RuntimeProfileFamily = .lean,
        filesystemBuilder: String = "builder-v1",
        minimum: RuntimeProtocolVersion = .init(major: 1, minor: 0),
        maximum: RuntimeProtocolVersion = .init(major: 1, minor: 0),
        operations: [String] = ["prepare", "exec", "ping", "shutdown"],
        roles overrideRoles: [String]? = nil,
        adapterCommit: String = String(repeating: "a", count: 40),
        services: [String]? = nil
    ) throws -> String {
        let digest = "sha256:" + String(repeating: character, count: 64)
        let roles = overrideRoles ?? (profile == .lean
            ? ["kernel", "init-filesystem", "base-filesystem"]
            : ["kernel", "root-filesystem", "package-lock"])
        let bundle = bundleURL(digest)
        try directory(bundle)
        try directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try directory(blobs)

        var descriptors: [RuntimeArtifactDescriptor] = []
        for (index, role) in roles.enumerated() {
            let data = Data("\(character)-\(index)-\(role)".utf8)
            let hash = sha256(data)
            try file(blobs.appendingPathComponent(hash), data)
            descriptors.append(RuntimeArtifactDescriptor(
                role: role,
                sha256: hash,
                sizeBytes: Int64(data.count)))
        }

        let manifest = RuntimeManifest(
            runtimeDigest: digest,
            profileFamily: profile,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: minimum,
                maximum: maximum,
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3",
                port: 1024,
                commit: adapterCommit,
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: descriptors,
            operations: operations,
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: HostPlatform.workerMechanism,
                requiresProfileDigest: true),
            filesystemBuilder: filesystemBuilder,
            reservedHostServices: services)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try file(bundle.appendingPathComponent("manifest.json"), manifestData)
        let signature = try privateKey.signature(for: manifestData)
        let envelope = SignatureEnvelope(
            keyId: keyID,
            payloadSHA256: sha256(manifestData),
            signatureBase64: signature.base64EncodedString())
        try file(bundle.appendingPathComponent("signature.json"), try encoder.encode(envelope))
        return digest
    }

    func resign(_ digest: String, manifestData: Data) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let signature = try privateKey.signature(for: manifestData)
        let envelope = SignatureEnvelope(
            keyId: keyID,
            payloadSHA256: sha256(manifestData),
            signatureBase64: signature.base64EncodedString())
        try replace(
            bundleURL(digest).appendingPathComponent("signature.json"),
            try encoder.encode(envelope))
    }

    func rewriteManifest(
        _ digest: String,
        mutate: (inout [String: Any]) throws -> Void
    ) throws {
        let url = bundleURL(digest).appendingPathComponent("manifest.json")
        var object = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: url)) as? [String: Any])
        try mutate(&object)
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes])
        try replace(url, data)
        try resign(digest, manifestData: data)
    }

    func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: url.path)
    }

    func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeBundleError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path)
    }

    func replace(_ url: URL, _ data: Data) throws {
        try FileManager.default.removeItem(at: url)
        try file(url, data)
    }

    func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private func runtimeError(_ body: () throws -> Void) -> RuntimeBundleError? {
    do {
        try body()
        return nil
    } catch let error as RuntimeBundleError {
        return error
    } catch {
        return nil
    }
}

private func contractInstance(_ relative: String) throws -> Data {
    let wrapper = try #require(JSONSerialization.jsonObject(
        with: hostData(contentsOf: repositoryRoot.appendingPathComponent(relative)))
        as? [String: Any])
    return try JSONSerialization.data(
        withJSONObject: try #require(wrapper["instance"]),
        options: [.sortedKeys, .withoutEscapingSlashes])
}

@Test func frozenRuntimeManifestFixturesMatchStrictParser() throws {
    let lean = try RuntimeManifestParser.parseManifest(
        contractInstance("docs/contracts/fixtures/manifests/valid/runtime-lean.json"),
        limits: .init()).manifest
    let full = try RuntimeManifestParser.parseManifest(
        contractInstance("docs/contracts/fixtures/manifests/valid/runtime-full.json"),
        limits: .init()).manifest
    #expect(lean.profileFamily == .lean)
    #expect(full.profileFamily == .full)
    #expect(lean.artifacts.count == 3)
    #expect(full.artifacts.count == 3)

    #expect(runtimeError {
        _ = try RuntimeManifestParser.parseManifest(
            contractInstance("docs/contracts/fixtures/manifests/invalid/conflated-protocol.json"),
            limits: .init())
    } == .corrupt)
}

@Test func verifiesCanonicalSignedBundleAndRevalidatesIdentity() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "a")
    let store = try fixture.store()
    let bundle = try store.verify(digest: digest)

    #expect(bundle.manifest.runtimeDigest == digest)
    #expect(bundle.manifest.profileFamily == .lean)
    #expect(bundle.keyID == fixture.keyID)
    #expect(Set(bundle.artifacts.map(\.descriptor.role))
        == Set(["kernel", "init-filesystem", "base-filesystem"]))
    for artifact in bundle.artifacts {
        try store.revalidate(artifact: artifact, in: bundle)
        #expect(artifact.identity.sizeBytes == artifact.descriptor.sizeBytes)
    }
}

@Test func rejectsNoncanonicalDuplicateUnknownKeyAndBadSignature() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "b")
    let bundle = fixture.bundleURL(digest)
    let manifestURL = bundle.appendingPathComponent("manifest.json")
    let signatureURL = bundle.appendingPathComponent("signature.json")
    let canonical = try Data(contentsOf: manifestURL)
    let signature = try Data(contentsOf: signatureURL)

    let object = try #require(JSONSerialization.jsonObject(with: canonical) as? [String: Any])
    let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
    try fixture.replace(manifestURL, pretty)
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .corrupt)

    try fixture.replace(manifestURL, canonical)
    let unknown = try RuntimeTrustStore(keys: [
        "other": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
    ])
    let unknownStore = try RuntimeBundleStore(root: fixture.root, trustStore: unknown)
    #expect(runtimeError { _ = try unknownStore.verify(digest: digest) } == .untrusted)

    var envelope = try #require(JSONSerialization.jsonObject(with: signature) as? [String: Any])
    let encodedSignature = try #require(envelope["signatureBase64"] as? String)
    var signatureBytes = try #require(Data(base64Encoded: encodedSignature))
    signatureBytes[0] ^= 0xff
    envelope["signatureBase64"] = signatureBytes.base64EncodedString()
    let changed = try JSONSerialization.data(
        withJSONObject: envelope,
        options: [.sortedKeys, .withoutEscapingSlashes])
    try fixture.replace(signatureURL, changed)
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .untrusted)

    try fixture.replace(signatureURL, signature)
    let duplicate = Data(
        ("{" +
         "\"artifacts\":[]," +
         "\"runtimeDigest\":\"\(digest)\"," +
         "\"runtimeDigest\":\"\(digest)\"" +
         "}").utf8)
    try fixture.replace(manifestURL, duplicate)
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .corrupt)
}

@Test func rejectsUnsafeFilesAndDetectsIdentityReplacement() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "c")
    let store = try fixture.store()
    let verified = try store.verify(digest: digest)
    let artifact = try #require(verified.artifacts.first)

    let original = try Data(contentsOf: artifact.url)
    try fixture.replace(artifact.url, original)
    #expect(runtimeError {
        try store.revalidate(artifact: artifact, in: verified)
    } == .corrupt)

    #expect(chmod(artifact.url.path, 0o644) == 0)
    #expect(runtimeError { _ = try store.verify(digest: digest) } == .corrupt)
    #expect(chmod(artifact.url.path, 0o600) == 0)

    let target = fixture.root.appendingPathComponent("outside")
    try fixture.file(target, original)
    try FileManager.default.removeItem(at: artifact.url)
    #expect(symlink(target.path, artifact.url.path) == 0)
    #expect(runtimeError { _ = try store.verify(digest: digest) } == .corrupt)
}

@Test func descriptorTraversalRejectsSwappedIntermediateDirectories() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "f")
    let bundle = fixture.bundleURL(digest)
    let blobs = bundle.appendingPathComponent("blobs")
    let relocated = fixture.root.appendingPathComponent("relocated-blobs")
    #expect(rename(blobs.path, relocated.path) == 0)
    #expect(symlink(relocated.path, blobs.path) == 0)
    #expect(runtimeError {
        _ = try fixture.store().verify(digest: digest)
    } == .corrupt)

    let symlinkRoot = fixture.root.deletingLastPathComponent().appendingPathComponent(
        "koala-c10a-link-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: symlinkRoot) }
    #expect(symlink(fixture.root.path, symlinkRoot.path) == 0)
    #expect(runtimeError {
        _ = try RuntimeBundleStore(
            root: symlinkRoot,
            trustStore: fixture.trust)
    } == .corrupt)
}

@Test func frozenManifestFieldsAreStrictlyEnforced() throws {
    let characters = Array("0123456789abcdef")
    let mutations: [(inout [String: Any]) throws -> Void] = [
        { $0["extra"] = true },
        { $0["schemaVersion"] = 2 },
        // L05B: values no host knows (another host's are incompatible; see below).
        { $0["platform"] = "linux/riscv64" },
        { $0["profileFamily"] = "other" },
        { $0["deviceProfileMajor"] = 3 },
        {
            var sandbox = try #require($0["sandboxCompatibility"] as? [String: Any])
            sandbox["workerMechanism"] = "unconfined"
            $0["sandboxCompatibility"] = sandbox
        },
        {
            var guest = try #require($0["koalaGuestProtocol"] as? [String: Any])
            guest["minimum"] = ["major": 2, "minor": 0]
            guest["maximum"] = ["major": 1, "minor": 0]
            $0["koalaGuestProtocol"] = guest
        },
        {
            var adapter = try #require($0["upstreamAdapter"] as? [String: Any])
            adapter["kind"] = "unknown"
            $0["upstreamAdapter"] = adapter
        },
        {
            var artifacts = try #require($0["artifacts"] as? [[String: Any]])
            artifacts[1]["role"] = artifacts[0]["role"]
            $0["artifacts"] = artifacts
        },
        { $0["operations"] = ["prepare", "exec", "ping", "ping"] },
        {
            var sandbox = try #require($0["sandboxCompatibility"] as? [String: Any])
            sandbox["requiresProfileDigest"] = false
            $0["sandboxCompatibility"] = sandbox
        },
        { $0["filesystemBuilder"] = "" },
        { $0["reservedHostServices"] = ["unknown"] },
        { $0["runtimeDigest"] = "sha256:" + String(repeating: "A", count: 64) },
        {
            var artifacts = try #require($0["artifacts"] as? [[String: Any]])
            artifacts[0]["sizeBytes"] = 1.5
            $0["artifacts"] = artifacts
        },
        {
            var guest = try #require($0["koalaGuestProtocol"] as? [String: Any])
            guest["transcriptSHA256"] = "not-a-hash"
            $0["koalaGuestProtocol"] = guest
        },
    ]

    for (index, mutation) in mutations.enumerated() {
        let fixture = try BundleFixture()
        let digest = try fixture.makeBundle(character: characters[index])
        try fixture.rewriteManifest(digest, mutate: mutation)
        #expect(runtimeError {
            _ = try fixture.store().verify(digest: digest)
        } == .corrupt)
    }
}

/// L05B: a sound manifest made for another host is incompatible, with the
/// axis that differs (checked in order: platform, device profile, worker
/// mechanism), so a host can say why it refuses another's bundle. On
/// x86_64 Linux a Mac bundle differs in all three; on arm64 Linux from the
/// device profile on.
@Test func anotherHostsManifestIsIncompatibleNotCorrupt() throws {
    let otherPlatform = HostPlatform.guest == "linux/amd64" ? "linux/arm64" : "linux/amd64"
    let otherProfile: Int64 = HostPlatform.deviceProfileMajor == 1 ? 2 : 1
    let otherMechanism = HostPlatform.workerMechanism == "seatbelt-per-run" ? "landlock-seccomp-per-run" : "seatbelt-per-run"
    let cases: [((inout [String: Any]) throws -> Void, RuntimeCompatibilityFailure)] = [
        ({ $0["platform"] = otherPlatform }, .platform),
        ({ $0["deviceProfileMajor"] = otherProfile }, .deviceProfile),
        ({
            var sandbox = try #require($0["sandboxCompatibility"] as? [String: Any])
            sandbox["workerMechanism"] = otherMechanism
            $0["sandboxCompatibility"] = sandbox
        }, .sandbox),
        ({
            $0["platform"] = otherPlatform; $0["deviceProfileMajor"] = otherProfile
            var sandbox = try #require($0["sandboxCompatibility"] as? [String: Any])
            sandbox["workerMechanism"] = otherMechanism
            $0["sandboxCompatibility"] = sandbox
        }, .platform),
    ]
    for (index, (mutation, reason)) in cases.enumerated() {
        let fixture = try BundleFixture()
        let digest = try fixture.makeBundle(character: Array("bcde")[index])
        try fixture.rewriteManifest(digest, mutate: mutation)
        #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .incompatible(reason))
    }
    // This host's own manifest keeps its values through the parser.
    let fixture = try BundleFixture()
    let manifest = try fixture.store().verify(digest: try fixture.makeBundle(character: "f")).manifest
    #expect(manifest.platform == HostPlatform.guest)
    #expect(manifest.deviceProfileMajor == HostPlatform.deviceProfileMajor)
    #expect(manifest.sandboxCompatibility.workerMechanism == HostPlatform.workerMechanism)
}

@Test func signatureEnvelopeIsCanonicalExactAndPayloadBound() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "e")
    let url = fixture.bundleURL(digest).appendingPathComponent("signature.json")
    let original = try Data(contentsOf: url)
    var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])

    object["extra"] = true
    try fixture.replace(url, try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys, .withoutEscapingSlashes]))
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .corrupt)

    object.removeValue(forKey: "extra")
    object["payloadSHA256"] = String(repeating: "0", count: 64)
    try fixture.replace(url, try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys, .withoutEscapingSlashes]))
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .corrupt)

    let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
    try fixture.replace(url, pretty)
    #expect(runtimeError { _ = try fixture.store().verify(digest: digest) } == .corrupt)
}

@Test func compatibilityChecksEveryMutableAxisAndExplicitCapabilities() throws {
    let fixture = try BundleFixture()
    let currentDigest = try fixture.makeBundle(character: "1")
    let current = try fixture.store().verify(digest: currentDigest)
    let baseCapabilities = RuntimeHostCapabilities(profileFamily: .lean)

    let compatibleDigest = try fixture.makeBundle(character: "2")
    let compatible = try fixture.store().verify(digest: compatibleDigest)
    try RuntimeCompatibilityPolicy.validate(
        current: current,
        candidate: compatible,
        capabilities: baseCapabilities)

    let cases: [(String, RuntimeCompatibilityFailure)] = [
        (try fixture.makeBundle(character: "3", profile: .full), .profile),
        (try fixture.makeBundle(
            character: "4",
            minimum: .init(major: 2, minor: 0),
            maximum: .init(major: 2, minor: 1)), .protocolVersion),
        (try fixture.makeBundle(
            character: "5",
            operations: ["prepare", "exec", "ping"]), .operations),
        (try fixture.makeBundle(
            character: "6",
            roles: ["kernel", "init-filesystem", "unexpected"]), .artifactRoles),
        (try fixture.makeBundle(
            character: "7",
            filesystemBuilder: "builder-v2"), .filesystemBuilder),
        (try fixture.makeBundle(
            character: "8",
            adapterCommit: String(repeating: "b", count: 40)), .upstreamAdapter),
        (try fixture.makeBundle(
            character: "9",
            services: ["dev.koala.host-service.gpu.v1"]), .hostService),
    ]
    for (digest, reason) in cases {
        let candidate = try fixture.store().verify(digest: digest)
        #expect(runtimeError {
            try RuntimeCompatibilityPolicy.validate(
                current: current,
                candidate: candidate,
                capabilities: baseCapabilities)
        } == .incompatible(reason))
    }

    let extraDigest = try fixture.makeBundle(
        character: "a",
        roles: ["kernel", "init-filesystem", "base-filesystem", "debug-map"],
        services: ["dev.koala.host-service.gpu.v1"])
    let extra = try fixture.store().verify(digest: extraDigest)
    try RuntimeCompatibilityPolicy.validate(
        current: current,
        candidate: extra,
        capabilities: RuntimeHostCapabilities(
            profileFamily: .lean,
            additionalArtifactRoles: ["debug-map"],
            reservedHostServices: ["dev.koala.host-service.gpu.v1"]))
}

@Test func availabilityIsSortedRedactedAndDoesNotHideOtherCandidates() throws {
    let fixture = try BundleFixture()
    let currentDigest = try fixture.makeBundle(character: "1")
    _ = try fixture.makeBundle(character: "3", filesystemBuilder: "other")
    let corruptDigest = try fixture.makeBundle(character: "4")
    _ = try fixture.makeBundle(character: "2")
    let corruptBundle = fixture.bundleURL(corruptDigest)
    let manifestObject = try #require(JSONSerialization.jsonObject(
        with: Data(contentsOf: corruptBundle.appendingPathComponent("manifest.json")))
        as? [String: Any])
    let manifestArtifacts = try #require(manifestObject["artifacts"] as? [[String: Any]])
    let corruptHash = try #require(manifestArtifacts.first?["sha256"] as? String)
    let corruptArtifact = corruptBundle.appendingPathComponent("blobs/sha256/\(corruptHash)")
    try Data("changed".utf8).write(to: corruptArtifact)
    #expect(chmod(corruptArtifact.path, 0o600) == 0)

    let store = try fixture.store()
    let current = try store.verify(digest: currentDigest)
    let entries = try store.availability(
        current: current,
        capabilities: RuntimeHostCapabilities(profileFamily: .lean))

    #expect(entries.map(\.digest) == entries.map(\.digest).sorted())
    #expect(entries.count == 3)
    #expect(entries[0].status == .compatible)
    #expect(entries[0].rejectionCode == nil)
    #expect(entries[1].rejectionCode == RuntimeCompatibilityFailure.filesystemBuilder.rawValue)
    #expect(entries[2].rejectionCode == RuntimeBundleError.corrupt.code)
    #expect(entries.allSatisfy {
        $0.rejectionCode == nil || !$0.rejectionCode!.contains("/")
    })
}

@Test func enforcesArtifactAndDiscoveryBudgets() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "d")
    let constrained = RuntimeBundleLimits(
        maximumManifestBytes: 1_048_576,
        maximumSignatureBytes: 16_384,
        maximumArtifacts: 64,
        maximumArtifactBytes: 2,
        maximumTotalArtifactBytes: 10,
        maximumBundleEntries: 256)
    #expect(runtimeError {
        _ = try fixture.store(limits: constrained).verify(digest: digest)
    } == .resourceExhausted)

    let directory = fixture.root.appendingPathComponent("bundles/sha256")
    for index in 0...256 {
        let name = String(format: "%064x", index)
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try fixture.directory(url)
        }
    }
    let normalStore = try fixture.store()
    let current = try normalStore.verify(digest: digest)
    #expect(runtimeError {
        _ = try normalStore.availability(
            current: current,
            capabilities: RuntimeHostCapabilities(profileFamily: .lean))
    } == .resourceExhausted)
}

// C26 (#309): an artifact's verification is remembered while its file is
// unchanged, and only in a store that asks for it.

private func remembering(_ fixture: BundleFixture, minimumAge: TimeInterval = 0) throws -> RuntimeBundleStore {
    try RuntimeBundleStore(
        root: fixture.root, trustStore: fixture.trust, limits: .init(),
        remembersVerification: true, recordMinimumAge: minimumAge)
}

private func records(_ fixture: BundleFixture) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(
        atPath: fixture.root.appendingPathComponent("verified").path)) ?? []).sorted()
}

@Test func aVerifiedArtifactIsRememberedUntilItsFileChanges() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "d")
    let store = try remembering(fixture)

    let first = try store.verify(digest: digest)
    #expect(first.artifacts.allSatisfy { $0.verification == .hashed })
    #expect(records(fixture).count == first.artifacts.count)
    let directory = fixture.root.appendingPathComponent("verified")
    var status = stat()
    #expect(stat(directory.path, &status) == 0 && (status.st_mode & 0o777) == 0o700)
    for name in records(fixture) {
        #expect(stat(directory.appendingPathComponent(name).path, &status) == 0 && (status.st_mode & 0o777) == 0o600)
    }

    let second = try store.verify(digest: digest)
    #expect(second.artifacts.allSatisfy { $0.verification == .remembered })
    #expect(second == first)  // the same files: equal whether hashed or remembered
    for artifact in second.artifacts { try store.revalidate(artifact: artifact, in: second) }

    // The same bytes written again: a new stamp, so hashed again, and it passes.
    let artifact = try #require(second.artifacts.first)
    let bytes = try Data(contentsOf: artifact.url)
    try fixture.replace(artifact.url, bytes)
    let third = try store.verify(digest: digest)
    #expect(third.artifacts.first { $0.descriptor == artifact.descriptor }?.verification == .hashed)
    #expect(try store.verify(digest: digest).artifacts.allSatisfy { $0.verification == .remembered })

    // Other bytes of the same size: the stamp moved, the hash fails.
    var corrupt = bytes
    corrupt[0] ^= 0xff
    try fixture.replace(artifact.url, corrupt)
    #expect(runtimeError { _ = try store.verify(digest: digest) } == .corrupt)
}

@Test func aChangeInPlaceIsNoticedThroughTheStamp() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "e")
    let store = try remembering(fixture)
    let artifact = try #require(try store.verify(digest: digest).artifacts.first)

    // Written in place, same inode and size: the change time moves (after a
    // tick of the coarse file clock).
    Thread.sleep(forTimeInterval: 0.05)
    let handle = try FileHandle(forWritingTo: artifact.url)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data([0x00]))
    try handle.close()
    #expect(runtimeError { _ = try store.verify(digest: digest) } == .corrupt)
}

@Test func aRecordThatFailsAnyCheckIsIgnoredNotTrusted() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "f")
    let store = try remembering(fixture)
    _ = try store.verify(digest: digest)
    let directory = fixture.root.appendingPathComponent("verified")
    let name = try #require(records(fixture).first)
    let url = directory.appendingPathComponent(name)
    let good = try Data(contentsOf: url)
    let object = try #require(JSONSerialization.jsonObject(with: good) as? [String: Any])
    func hashedAgain() throws -> Bool {
        let bundle = try store.verify(digest: digest)
        return bundle.artifacts.first { name.hasSuffix("." + $0.descriptor.sha256) }?.verification == .hashed
    }

    // Another SHA-256 named: hashed (and the record written again).
    var other = object
    other["sha256"] = String(repeating: "0", count: 64)
    try fixture.replace(url, try JSONSerialization.data(withJSONObject: other))
    #expect(try hashedAgain())

    // A wrong stamp.
    var stamp = try #require(object["stamp"] as? [String: Any])
    stamp["inode"] = 1
    var moved = object
    moved["stamp"] = stamp
    try fixture.replace(url, try JSONSerialization.data(withJSONObject: moved))
    #expect(try hashedAgain())

    // Not JSON; group-readable; a link to a good copy.
    try fixture.replace(url, Data("not json".utf8))
    #expect(try hashedAgain())
    try fixture.replace(url, good)
    #expect(chmod(url.path, 0o640) == 0)
    #expect(try hashedAgain())
    let copy = fixture.root.appendingPathComponent("copy")
    try fixture.file(copy, try Data(contentsOf: url))
    try FileManager.default.removeItem(at: url)
    #expect(symlink(copy.path, url.path) == 0)
    #expect(try hashedAgain())
}

@Test func withoutARecordDirectoryItStillVerifiesAndOffByDefaultWritesNone() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "9")
    // Off (a release folder): nothing written, every verify hashes.
    let plain = try fixture.store()
    _ = try plain.verify(digest: digest)
    #expect(records(fixture).isEmpty)
    #expect(try plain.verify(digest: digest).artifacts.allSatisfy { $0.verification == .hashed })
    #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("verified").path))

    // The directory can't be made (a file in its place): verify still works.
    try fixture.file(fixture.root.appendingPathComponent("verified"), Data())
    let store = try remembering(fixture)
    #expect(try store.verify(digest: digest).artifacts.allSatisfy { $0.verification == .hashed })
    #expect(try store.verify(digest: digest).artifacts.allSatisfy { $0.verification == .hashed })
}

@Test func aFileChangedJustBeforeItsHashIsNotRemembered() throws {
    let fixture = try BundleFixture()
    let digest = try fixture.makeBundle(character: "8")
    // Just written, so within the minimum age: hashed, matched, not recorded.
    let store = try remembering(fixture, minimumAge: 60)
    #expect(try store.verify(digest: digest).artifacts.allSatisfy { $0.verification == .hashed })
    #expect(records(fixture).isEmpty)
    #expect(try store.verify(digest: digest).artifacts.allSatisfy { $0.verification == .hashed })
}
