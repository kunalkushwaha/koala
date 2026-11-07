import Crypto
import Foundation
import KoalaConfiguration
import KoalaCore
@_spi(Testing) import KoalaRelease
import KoalaRuntimeBundle
import KoalaSystem
#if canImport(Security)
import Security
#endif
import Testing

#if canImport(Security)
/// A temporary file keychain; the login keychain is never touched.
private final class TestKeychain {
    let path: String
    private var reference: SecKeychain?

    init(_ directory: URL) throws {
        path = directory.appendingPathComponent("test.keychain-db").path
        let password = "r01b-test"
        let status = password.withCString {
            SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &reference)
        }
        guard status == errSecSuccess else { throw ReleaseKeyError.keychain(status) }
    }

    deinit { if let reference { SecKeychainDelete(reference) } }
}
#else
/// L05A: a temporary key directory; the user's own is never touched.
private final class TestKeychain {
    let path: String
    init(_ directory: URL) throws { path = directory.appendingPathComponent("keys").path }
}
#endif

private func temporaryDirectory(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/r01b-\(tag)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

/// L05C: the guest agent's provenance input (Linux builds vminitd from source).
#if canImport(Darwin)
private let vminitInput = "vminit-image"
#else
private let vminitInput = "vminitd-build"
#endif

/// A small R01A-shaped runtime build (contents are not bootable).
private func runtimeBuild(in root: URL) throws -> URL {
    let build = root.appendingPathComponent("runtime-build")
    for (path, text) in [
        ("lean/vmlinux.container", "lean kernel"), ("lean/init.ext4", "init"), ("lean/base.ext4", "alpine"),
        ("lean/writable.ext4", "writable"), ("full/vmlinux-\(HostPlatform.hostArchitecture)", "full kernel"),
        ("full/package-lock.txt", "systemd\t255\tarm64\n"),
        ("guest-tools/busybox", "busybox"), ("guest-tools/koala-exec-status", "status"),
        ("guest-tools/koala-transfer", "transfer"),
        ("content/licenses-lean.json", "{\"lean\":true}"), ("content/licenses-full.json", "{\"full\":true}"),
        ("validator.txt", "R01A validation passed: 15 checks (test)"),
        ("provenance.json", #"{"inputs":[{"name":"\#(vminitInput)","sha256":"\#(String(repeating: "4", count: 64))"},{"name":"ubuntu-base-image","reference":"docker.io/library/ubuntu@sha256:\#(String(repeating: "a", count: 64))","sha256":"\#(String(repeating: "a", count: 64))"}]}"#),
    ] { try write(text, build.appendingPathComponent(path)) }
    let rootImage = build.appendingPathComponent("full/root-8192.ext4")
    FileManager.default.createFile(atPath: rootImage.path, contents: nil)
    let handle = try FileHandle(forWritingTo: rootImage)
    try handle.truncate(atOffset: 256 * 1_048_576); try handle.close()
    return build
}

private func buildRelease(_ root: URL, keychain: TestKeychain, keyID: String = "r01b-test", includeFull: Bool = true)
    throws -> (release: URL, trust: [String: Data]) {
    let store = try ReleaseKeyStore(path: keychain.path)
    let publicKey = try store.create(keyID: keyID)
    let transcripts = root.appendingPathComponent("transcripts")
    try write("lean transcript", transcripts.appendingPathComponent("lean.jsonl"))
    try write("full transcript", transcripts.appendingPathComponent("full.jsonl"))
    let release = root.appendingPathComponent("release")
    _ = try ReleaseBuilder.build(ReleaseInputs(
        runtimeBuild: try runtimeBuild(in: root), version: "0.1.0-test", keyID: keyID, output: release,
        leanTranscript: transcripts.appendingPathComponent("lean.jsonl"),
        fullTranscript: transcripts.appendingPathComponent("full.jsonl"),
        catalogResources: CatalogResources(vcpus: 2, memoryMiB: 1024, diskMiB: 256), includeFull: includeFull),
        key: try store.signingKey(keyID: keyID))
    return (release, [keyID: publicKey.rawRepresentation])
}

/// R02T: a release made with a given lean control filesystem keeps one lean
/// digest across bundlings, and its control blob is that file byte for byte.
/// A fresh control filesystem gives another digest.
@Test func aGivenLeanControlKeepsTheLeanDigestAcrossBundlings() throws {
    let root = try temporaryDirectory("lean-control"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let store = try ReleaseKeyStore(path: keychain.path)
    let publicKey = try store.create(keyID: "r02t-test")
    let key = try store.signingKey(keyID: "r02t-test")
    let trust = ["r02t-test": publicKey.rawRepresentation]
    let build = try runtimeBuild(in: root)
    try write("lean transcript", root.appendingPathComponent("lean.jsonl"))
    try write("full transcript", root.appendingPathComponent("full.jsonl"))
    let control = root.appendingPathComponent("published-control.ext4")
    try write("the published lean control filesystem", control)

    func bundle(_ name: String, control: URL?) throws -> (URL, VerifiedRelease) {
        let release = root.appendingPathComponent(name)
        _ = try ReleaseBuilder.build(ReleaseInputs(
            runtimeBuild: build, version: "0.1.0-test", keyID: "r02t-test", output: release,
            leanTranscript: root.appendingPathComponent("lean.jsonl"),
            fullTranscript: root.appendingPathComponent("full.jsonl"),
            catalogResources: CatalogResources(vcpus: 2, memoryMiB: 1024, diskMiB: 256),
            leanControl: control), key: key)
        return (release, try ReleaseVerifier.verify(release, trust: trust))
    }
    let (first, a) = try bundle("first", control: control)
    let (second, b) = try bundle("second", control: control)
    #expect(a.leanDigest == b.leanDigest)
    let lean = "bundles/sha256/\(a.leanDigest.dropFirst(7))"
    #expect(try Data(contentsOf: first.appendingPathComponent("\(lean)/manifest.json"))
        == Data(contentsOf: second.appendingPathComponent("\(lean)/manifest.json")))
    let hex = SHA256.hash(data: try Data(contentsOf: control)).map { String(format: "%02x", $0) }.joined()
    let blob = first.appendingPathComponent("\(lean)/blobs/sha256/\(hex)")
    #expect(try Data(contentsOf: blob) == Data(contentsOf: control))
    #expect(a.fullDigest != nil && a.catalogDigest != nil, "the full runtime is still bundled")

    let (_, fresh) = try bundle("fresh", control: nil)
    #expect(fresh.leanDigest != a.leanDigest)
    #expect(throws: ReleaseError.self, "a missing control file is refused") {
        _ = try bundle("missing", control: root.appendingPathComponent("absent.ext4"))
    }
}

@Test func releaseKeyIsCreatedOnceAndOnlyInTheKeychain() throws {
    let root = try temporaryDirectory("key"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let store = try ReleaseKeyStore(path: keychain.path)
    #expect(throws: ReleaseKeyError.invalidKeyID) { try store.create(keyID: "Bad/Key") }
    #expect(throws: ReleaseKeyError.notFound) { try store.signingKey(keyID: "r01b-key") }
    let publicKey = try store.create(keyID: "r01b-key")
    #expect(throws: ReleaseKeyError.exists, "an existing key is never overwritten") {
        try store.create(keyID: "r01b-key")
    }
    let privateKey = try store.signingKey(keyID: "r01b-key")
    #expect(privateKey.publicKey.rawRepresentation == publicKey.rawRepresentation)
    #if canImport(Security)
    for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
        let data = try Data(contentsOf: root.appendingPathComponent(name))
        #expect(data.range(of: privateKey.rawRepresentation) == nil, "\(name) holds no plain key bytes")
    }
    #endif
}

@Test func releaseVerifiesAndDerivesRuntimeDigestsFromContent() throws {
    let root = try temporaryDirectory("verify"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain)
    let verified = try ReleaseVerifier.verify(release, trust: trust)
    #expect(verified.leanDigest != verified.fullDigest!)
    let store = try RuntimeBundleStore(root: release, trustStore: try RuntimeTrustStore(keys: trust))
    for digest in [verified.leanDigest, verified.fullDigest!] {
        #expect(try ReleaseBuilder.runtimeDigest(of: store.verify(digest: digest).manifest) == digest)
    }
    let catalog = try CatalogEntryStore(root: release, trustStore: try RuntimeTrustStore(keys: trust))
        .verify(digest: verified.catalogDigest!).manifest
    #expect(catalog.catalogId == "ubuntu-24.04" && catalog.runtimeFamily == "ubuntu-24.04-full-v1")
    #expect(catalog.imageDigest == verified.fullRoot!.digest)

    // The private key appears nowhere in the release, in any encoding.
    let key = try ReleaseKeyStore(path: keychain.path).signingKey(keyID: "r01b-test").rawRepresentation
    let encodings = [key, Data(key.base64EncodedString().utf8),
                     Data(key.map { String(format: "%02x", $0) }.joined().utf8)]
    let walker = FileManager.default.enumerator(atPath: release.path)!
    var scanned = 0
    while let relative = walker.nextObject() as? String {
        let url = release.appendingPathComponent(relative)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
        let data = try Data(contentsOf: url); scanned += 1
        #expect(encodings.allSatisfy { data.range(of: $0) == nil }, "\(relative) holds no key bytes")
    }
    #expect(scanned >= 16)
}

@Test func tamperedReleasesAreRejected() throws {
    let root = try temporaryDirectory("tamper"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain)
    let verified = try ReleaseVerifier.verify(release, trust: trust)
    let full = "bundles/sha256/\(verified.fullDigest!.dropFirst(7))"
    let lockBlob = try FileManager.default.contentsOfDirectory(
        atPath: release.appendingPathComponent("\(full)/blobs/sha256").path).sorted().first!
    let cases: [(String, (URL) throws -> Void)] = [
        ("blob byte", { try Data("changed".utf8).write(to: $0.appendingPathComponent("\(full)/blobs/sha256/\(lockBlob)")) }),
        ("manifest", { url in
            let path = url.appendingPathComponent("\(full)/manifest.json")
            let text = try String(contentsOf: path, encoding: .utf8)
            try Data(text.replacingOccurrences(of: "\"shutdown\"", with: "\"reboot\"").utf8).write(to: path)
        }),
        ("catalog", { url in
            let path = url.appendingPathComponent("catalogs/sha256/\(verified.catalogDigest!.dropFirst(7))/manifest.json")
            let text = try String(contentsOf: path, encoding: .utf8)
            try Data(text.replacingOccurrences(of: "\"vcpus\":2", with: "\"vcpus\":8").utf8).write(to: path)
        }),
        ("index", { url in
            let path = url.appendingPathComponent("release.json")
            let text = try String(contentsOf: path, encoding: .utf8)
            try Data(text.replacingOccurrences(of: "0.1.0-test", with: "0.1.1-test").utf8).write(to: path)
        }),
        ("extra file", { try Data("x".utf8).write(to: $0.appendingPathComponent("licenses/extra.json")) }),
    ]
    let control = root.appendingPathComponent("copy-control")
    try FileManager.default.copyItem(at: release, to: control)
    #expect(try ReleaseVerifier.verify(control, trust: trust).fullDigest == verified.fullDigest,
            "an untouched copy verifies, so failures below come from the change")
    for (name, mutate) in cases {
        let copy = root.appendingPathComponent("copy-\(name.replacingOccurrences(of: " ", with: "-"))")
        try FileManager.default.copyItem(at: release, to: copy)
        try mutate(copy)
        do {
            _ = try ReleaseVerifier.verify(copy, trust: trust)
            Issue.record("\(name) was accepted")
        } catch let error as ReleaseError {
            guard case .verification = error else { Issue.record("\(name): \(error)"); continue }
        }
    }
    let stranger = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    #expect(throws: ReleaseError.verification("release index is not signed by a trusted key")) {
        try ReleaseVerifier.verify(release, trust: ["r01b-test": stranger])
    }
    #expect(try ReleaseVerifier.verify(release, trust: trust).fullDigest == verified.fullDigest,
            "the original still verifies")
}

@Test func importRecordsTheArtifactsAndIsIdempotent() async throws {
    let root = try temporaryDirectory("import"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain)
    let artifacts = root.appendingPathComponent("artifacts"), state = root.appendingPathComponent("state")
    let first = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: state)
    #expect(first.imported.count == 3 && first.alreadyPresent.isEmpty)
    let second = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: state)
    #expect(second.imported.isEmpty && second.alreadyPresent.count == 3)
    let defaults = first.configuration["defaultRuntimeDigests"] as? [String: String]
    let families = first.configuration["runtimeDigestsByFamily"] as? [String: String]
    let store = try StateStore(root: state, managerID: "r01b-test-read")
    let bundles = try await store.artifacts(kind: "runtime-bundle").map(\.digest).sorted()
    #expect(bundles == [defaults?["lean"], families?["ubuntu-24.04-full-v1"]].compactMap { $0 }.sorted())
    #expect(try await store.artifacts(kind: "catalog-root-ext4").count == 1)
}

// C36 (#398): a byte changed in place in an imported blob, or a bundle gone,
// is found by `damage(in:)`; the next import replaces or adds it from the
// verified release and leaves nothing aside.
@Test func aDamagedBundleIsFoundAndReplacedByTheNextImport() async throws {
    let root = try temporaryDirectory("repair"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain)
    let artifacts = root.appendingPathComponent("artifacts"), state = root.appendingPathComponent("state")
    let first = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: state)
    #expect(ReleaseImporter.damage(in: first.configuration, artifactRoot: artifacts) == nil)

    let lean = try #require((first.configuration["defaultRuntimeDigests"] as? [String: String])?["lean"])
    let unit = "bundles/sha256/\(lean.dropFirst(7))"
    let blobs = artifacts.appendingPathComponent(unit + "/blobs/sha256")
    let names = try FileManager.default.contentsOfDirectory(atPath: blobs.path).sorted()
    let blob = blobs.appendingPathComponent(try #require(names.first))
    let original = try Data(contentsOf: blob)
    let handle = try FileHandle(forUpdating: blob)
    try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([original[0] ^ 0xff])); try handle.close()
    let found = ReleaseImporter.damage(in: first.configuration, artifactRoot: artifacts)
    #expect(found?.hasPrefix("runtime \(lean): ") == true, "\(found ?? "nil")")

    let second = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: state)
    #expect(second.replaced == [unit] && second.imported.isEmpty && second.alreadyPresent.count == 2)
    #expect(try Data(contentsOf: blob) == original)
    #expect(ReleaseImporter.damage(in: second.configuration, artifactRoot: artifacts) == nil)
    let left = try FileManager.default.contentsOfDirectory(atPath: artifacts.appendingPathComponent("bundles/sha256").path)
    #expect(left.allSatisfy { !$0.contains(".damaged-") && !$0.contains(".importing-") }, "\(left)")

    // A bundle that is gone is damage too, and the next import adds it back.
    try FileManager.default.removeItem(at: artifacts.appendingPathComponent(unit))
    #expect(ReleaseImporter.damage(in: first.configuration, artifactRoot: artifacts) != nil)
    let third = try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifacts, stateRoot: state)
    #expect(third.imported == [unit] && third.replaced.isEmpty)
    #expect(ReleaseImporter.damage(in: third.configuration, artifactRoot: artifacts) == nil)
}

@Test func leanOnlyReleaseVerifiesAndImportsWithoutACatalog() async throws {
    let root = try temporaryDirectory("lean"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain, includeFull: false)
    let verified = try ReleaseVerifier.verify(release, trust: trust)
    #expect(verified.fullDigest == nil && verified.catalogDigest == nil)
    #expect(!FileManager.default.fileExists(atPath: release.appendingPathComponent("catalogs").path))
    #expect(verified.index.files.allSatisfy { !$0.path.hasPrefix("catalogs/") && $0.path != "licenses/full.json" })
    let result = try await ReleaseImporter.importRelease(
        release, trust: trust, artifactRoot: root.appendingPathComponent("artifacts"),
        stateRoot: root.appendingPathComponent("state"))
    #expect(result.imported.count == 1)
    #expect((result.configuration["catalogDigests"] as? [String: String]) == [:])
    #expect((result.configuration["runtimeDigestsByFamily"] as? [String: String]) == [:])
    #expect((result.configuration["defaultRuntimeDigests"] as? [String: String]) == ["lean": verified.leanDigest])
}

@Test func theTemplateIndexSignatureIsTheReleaseEnvelope() throws {
    // W15: what `koala-runtime sign` writes, the template index check accepts.
    let root = try temporaryDirectory("w15"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let store = try ReleaseKeyStore(path: keychain.path)
    let trust = ["w15-test": try store.create(keyID: "w15-test").rawRepresentation]
    let index = root.appendingPathComponent("index.json"), signature = root.appendingPathComponent("index.json.sig")
    try write(#"{"schemaVersion":1,"serial":3,"templates":[]}"#, index)
    let digest = try DetachedSignature.sign(input: index, output: signature,
                                            key: try store.signingKey(keyID: "w15-test"), keyID: "w15-test")
    let verified = try TemplateIndex.verify(index: try Data(contentsOf: index), signature: try Data(contentsOf: signature),
                                            trust: trust)
    #expect(verified.serial == 3 && verified.keyID == "w15-test")
    #expect(digest == TemplateIndex.sha256(try Data(contentsOf: index)))
    var status = stat()
    #expect(lstat(signature.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
    // It never overwrites a signature.
    #expect(throws: (any Error).self) {
        try DetachedSignature.sign(input: index, output: signature, key: try store.signingKey(keyID: "w15-test"), keyID: "w15-test")
    }
}

#if !canImport(Darwin)
/// L05A: publish on Linux, then pull by digest: the same files byte for
/// byte, the full root sparse again; publishing again uploads nothing.
@Test func aReleasePublishedOnLinuxPullsBackIdentical() async throws {
    let root = try temporaryDirectory("publish"); defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TestKeychain(root)
    let (release, trust) = try buildRelease(root, keychain: keychain)
    let registry = try MemoryRegistry(); defer { registry.server.close() }
    let published = try await ReleaseOCI.publish(release: release, trust: trust, client: registry.client(),
                                                  tag: "0.1.0-test", scratch: root.appendingPathComponent("scratch"))
    #expect(published.reference.hasPrefix("\(registry.server.host)/koala/runtime@sha256:"))
    #expect(published.uploaded > 0 && published.uploaded == registry.uploads)
    let again = try await ReleaseOCI.publish(release: release, trust: trust, client: registry.client(),
                                             tag: "0.1.0-test", scratch: root.appendingPathComponent("scratch2"))
    #expect(again.uploaded == 0 && again.reference == published.reference)

    let output = root.appendingPathComponent("pulled")
    let digest = String(published.reference.split(separator: "@").last!)
    let pulled = try await ReleaseOCI.pull(digest: digest, client: registry.client(), trust: trust, output: output)
    #expect(pulled.downloadedFiles == pulled.verified.index.files.count && pulled.keptFiles == 0)
    for path in pulled.verified.index.files.map(\.path) + [ReleaseIndex.fileName, ReleaseIndex.signatureName] {
        #expect(try Data(contentsOf: output.appendingPathComponent(path))
            == Data(contentsOf: release.appendingPathComponent(path)), "\(path)")
    }
    let fullRoot = pulled.verified.index.files.first { $0.sizeBytes == 256 * 1_048_576 }!
    var status = stat()
    #expect(lstat(output.appendingPathComponent(fullRoot.path).path, &status) == 0
        && Int64(status.st_blocks) * 512 < fullRoot.sizeBytes / 4, "the pulled full root is sparse")
    // A second pull keeps every file.
    let resumed = try await ReleaseOCI.pull(digest: digest, client: registry.client(), trust: trust, output: output)
    #expect(resumed.downloadedFiles == 0 && resumed.keptFiles == pulled.verified.index.files.count)
}
#endif
