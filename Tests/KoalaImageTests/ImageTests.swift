import Crypto
import Foundation
import Testing
import KoalaAPI
import KoalaCore
@_spi(Testing) @testable import KoalaImage

private final class MemoryCredentials: RegistryCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: RegistryCredential] = [:]
    func store(_ credential: RegistryCredential) throws {
        lock.withLock { values[credential.id] = credential }
    }
    func load(id: String) throws -> RegistryCredential {
        try lock.withLock {
            guard let value = values[id] else { throw CredentialStoreError.notFound }
            return value
        }
    }
    func delete(id: String) throws -> Bool { lock.withLock { values.removeValue(forKey: id) != nil } }
}

private actor FetchCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

private func temporaryRoot(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c03-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private struct TarFixtureEntry {
    let name: String
    let body: Data
    let type: UInt8
    let link: String

    init(_ name: String, body: Data = Data(), type: UInt8 = 0x30, link: String = "") {
        self.name = name; self.body = body; self.type = type; self.link = link
    }
}

private func tarFixture(_ entries: [TarFixtureEntry]) -> Data {
    func field(_ value: String, width: Int, in header: inout [UInt8], at offset: Int) {
        let bytes = Array(value.utf8.prefix(width))
        header.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }
    func octal(_ value: Int, width: Int) -> String {
        let digits = String(value, radix: 8)
        return String(repeating: "0", count: max(0, width - digits.count - 1)) + digits + "\0"
    }
    var archive = Data()
    for entry in entries {
        var header = [UInt8](repeating: 0, count: 512)
        field(entry.name, width: 100, in: &header, at: 0)
        field(octal(0o644, width: 8), width: 8, in: &header, at: 100)
        field(octal(0, width: 8), width: 8, in: &header, at: 108)
        field(octal(0, width: 8), width: 8, in: &header, at: 116)
        field(octal(entry.body.count, width: 12), width: 12, in: &header, at: 124)
        field(octal(1_700_000_000, width: 12), width: 12, in: &header, at: 136)
        for index in 148..<156 { header[index] = 0x20 }
        header[156] = entry.type
        field(entry.link, width: 100, in: &header, at: 157)
        field("ustar\0", width: 6, in: &header, at: 257)
        field("00", width: 2, in: &header, at: 263)
        let checksum = header.reduce(0) { $0 + Int($1) }
        field(String(format: "%06o\0 ", checksum), width: 8, in: &header, at: 148)
        archive.append(contentsOf: header); archive.append(entry.body)
        archive.append(Data(repeating: 0, count: (512 - entry.body.count % 512) % 512))
    }
    archive.append(Data(repeating: 0, count: 1024))
    return archive
}

private func validateTar(
    _ entries: [TarFixtureEntry], limits: ExtractionLimits = ExtractionLimits()
) throws -> ExtractionReport {
    let root = try temporaryRoot("archive")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("layer.tar")
    try tarFixture(entries).write(to: url)
    return try LayerExtractor.validateArchiveForTesting(url: url, limits: limits)
}

@Test func referencesNormalizeAndRejectAmbiguity() throws {
    #expect(try OCIReference.parse("ubuntu").normalized
            == "registry-1.docker.io/library/ubuntu:latest")
    #expect(try OCIReference.parse("docker.io/acme/tool:v1").normalized
            == "registry-1.docker.io/acme/tool:v1")
    #expect(try OCIReference.parse("localhost:5443/acme/tool@sha256:" + String(repeating: "a", count: 64)).registry
            == "localhost:5443")
    #expect(throws: ImageError.invalidReference) { try OCIReference.parse("https://host/repo") }
    #expect(throws: ImageError.invalidReference) { try OCIReference.parse("host/repo@sha256:ABC") }
}

/// C56 (#432): `name:tag@digest`, as `docker images --digests` prints it, is
/// the digest's reference; the tag is dropped, as in Docker.
@Test func aReferenceWithATagAndADigestIsTheDigests() throws {
    let digest = "sha256:" + String(repeating: "b", count: 64)
    for raw in ["alpine:3@\(digest)", "registry-1.docker.io/library/alpine:3@\(digest)",
                "docker.io/library/alpine:3.20.1@\(digest)"] {
        let reference = try OCIReference.parse(raw)
        #expect(reference.normalized == "registry-1.docker.io/library/alpine@\(digest)", "\(raw)")
        #expect(reference.isDigest && reference.manifestPath == "/v2/library/alpine/manifests/\(digest)")
    }
    let local = try OCIReference.parse("localhost:5443/acme/tool:v1@\(digest)")
    #expect(local.registry == "localhost:5443" && local.repository == "acme/tool" && local.selector == digest)
    // Still refused: an empty tag, a bad digest, a second digest.
    for raw in ["alpine:@\(digest)", "alpine:3@sha256:abc", "alpine:3@\(digest)@\(digest)"] {
        #expect(throws: ImageError.invalidReference, "\(raw)") { try OCIReference.parse(raw) }
    }
    // A tag alone, and a digest alone, are as before.
    #expect(try OCIReference.parse("alpine:3").normalized == "registry-1.docker.io/library/alpine:3")
    #expect(try OCIReference.parse("alpine@\(digest)").normalized == "registry-1.docker.io/library/alpine@\(digest)")
}

@Test func challengeAndRedirectRulesAreStrict() throws {
    let challenge = try RegistryChallenge.parse(
        "Bearer realm=\"https://auth.example/token\",service=\"registry\",scope=\"repository:acme/tool:pull\"")
    #expect(challenge.scheme == .bearer)
    #expect(challenge.parameters["scope"] == "repository:acme/tool:pull")
    #expect(throws: ImageError.invalidChallenge) {
        try RegistryChallenge.parse("Digest realm=\"example\"")
    }
    #expect(RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "https://example.test:443/other")!))
    #expect(!RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "https://cdn.example.test/blob")!))
    #expect(!RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "http://example.test/path")!))
}

@Test func credentialUploadIsOwnerBoundExpiringAndSingleUse() async throws {
    let memory = MemoryCredentials()
    let uploads = CredentialUploadService(store: memory)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let first = try await uploads.begin(
        registry: "docker.io", username: "koala", ownerUID: 501,
        idempotencyKey: "same", now: start)
    let replay = try await uploads.begin(
        registry: "docker.io", username: "koala", ownerUID: 501,
        idempotencyKey: "same", now: start)
    #expect(first == replay)
    await #expect(throws: ImageError.credentialOwnerMismatch) {
        try await uploads.status(id: first.uploadId, ownerUID: 502, now: start)
    }
    let completed = try await uploads.upload(
        id: first.uploadId, ownerUID: 501, secret: Data("sentinel".utf8), now: start)
    #expect(completed.state == .completed)
    #expect(try memory.load(id: first.registryId).secret == Data("sentinel".utf8))
    await #expect(throws: ImageError.credentialUploadConsumed) {
        try await uploads.upload(
            id: first.uploadId, ownerUID: 501, secret: Data("again".utf8), now: start)
    }
    let expiring = try await uploads.begin(
        registry: "example.test", username: "x", ownerUID: 501, now: start)
    await #expect(throws: ImageError.credentialUploadExpired) {
        try await uploads.upload(
            id: expiring.uploadId, ownerUID: 501, secret: Data("late".utf8),
            now: start.addingTimeInterval(61))
    }
    #expect(try await uploads.logout(id: first.registryId))
    #expect(throws: CredentialStoreError.notFound) { try memory.load(id: first.registryId) }
}

// L01B2: the Keychain exists only on macOS (Linux secret store: L06).
#if canImport(Darwin)
@Test func keychainStoresSecretWithNonsecretMetadata() throws {
    let root = try temporaryRoot("keychain")
    defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TemporaryKeychain(
        url: root.appendingPathComponent("test.keychain-db"), password: "koala-test")
    let store = KeychainCredentialStore(keychain: keychain.reference)
    let expected = RegistryCredential(
        id: UUID().uuidString, registry: "registry.example", username: "developer",
        secret: Data("keychain-sentinel".utf8))
    try store.store(expected)
    #expect(try store.load(id: expected.id) == expected)
    #expect(try store.delete(id: expected.id))
    #expect(throws: CredentialStoreError.notFound) { try store.load(id: expected.id) }
}

#endif

@Test func contentPublicationCoalescesAndRejectsCorruption() async throws {
    let root = try temporaryRoot("content")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let bytes = Data(repeating: 0x6b, count: 128 * 1024)
    let descriptor = OCIDescriptor(
        mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
        digest: digest(bytes), size: Int64(bytes.count))
    let count = FetchCount()
    async let first = content.ensure(descriptor: descriptor, kind: "oci-layer") { url in
        await count.increment(); try await Task.sleep(for: .milliseconds(50))
        try bytes.write(to: url, options: .withoutOverwriting)
    }
    async let second = content.ensure(descriptor: descriptor, kind: "oci-layer") { url in
        await count.increment(); try bytes.write(to: url, options: .withoutOverwriting)
    }
    let (one, two) = try await (first, second)
    #expect(one == two)
    #expect(await count.value == 1)
    #expect(try await state.artifact(digest: descriptor.digest).logicalBytes == Int64(bytes.count))
    let attributes = try FileManager.default.attributesOfItem(atPath: one.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o400)

    let corrupt = OCIDescriptor(
        mediaType: descriptor.mediaType, digest: "sha256:" + String(repeating: "f", count: 64),
        size: 3)
    await #expect(throws: ImageError.self) {
        try await content.ensure(descriptor: corrupt, kind: "oci-layer") { url in
            try Data("bad".utf8).write(to: url)
        }
    }
    #expect(!FileManager.default.fileExists(
        atPath: root.appendingPathComponent("images/blobs/sha256/" + String(repeating: "f", count: 64)).path))
}

@Test func contentRootRejectsSymlinkedHierarchy() async throws {
    let root = try temporaryRoot("symlink")
    defer { try? FileManager.default.removeItem(at: root) }
    let outside = root.appendingPathComponent("outside")
    let images = root.appendingPathComponent("images")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: images.appendingPathComponent("blobs"), withDestinationURL: outside)
    let state = try StateStore(root: root.appendingPathComponent("state"))
    #expect(throws: ImageError.self) { _ = try ContentStore(root: images, state: state) }
}

@Test func binaryRoutesEnforceTypeBudgetAndPeerIdentity() async throws {
    let uploads = CredentialUploadService(store: MemoryCredentials())
    let stateRoot = try temporaryRoot("routes")
    defer { try? FileManager.default.removeItem(at: stateRoot) }
    let state = try StateStore(root: stateRoot.appendingPathComponent("state"))
    let content = try ContentStore(root: stateRoot.appendingPathComponent("images"), state: state)
    let images = ImagePullService(http: RegistryHTTPClient(), content: content, credentials: uploads)
    let operations = OperationService(store: state)
    let router = APIRouter(routes: ImageControlRoutes.make(
        uploads: uploads, images: images, operations: operations))
    let metadata = await router.route(APIRequest(
        method: "POST", path: "/v1/registry-logins",
        headers: ["content-type": "application/json"],
        body: Data("{\"registry\":\"docker.io\",\"username\":\"u\"}".utf8), peerUID: 501))
    #expect(metadata.status == 201)
    let view = try JSONDecoder().decode(CredentialUploadView.self, from: metadata.body)
    let wrongType = await router.route(APIRequest(
        method: "PUT", path: "/v1/credential-uploads/\(view.uploadId)",
        headers: ["content-type": "text/plain"], body: Data("secret".utf8), peerUID: 501))
    #expect(wrongType.status == 400)
    let wrongOwner = await router.route(APIRequest(
        method: "PUT", path: "/v1/credential-uploads/\(view.uploadId)",
        headers: ["content-type": "application/octet-stream"],
        body: Data("secret".utf8), peerUID: 502))
    #expect(wrongOwner.status == 403)
}

@Test func archiveValidationEnforcesConfinementAndBudgets() throws {
    let valid = try validateTar([
        TarFixtureEntry("safe/", type: 0x35),
        TarFixtureEntry("safe/file", body: Data("abc".utf8)),
        TarFixtureEntry("safe/hard", type: 0x31, link: "safe/file"),
    ])
    #expect(valid.entries == 3 && valid.expandedBytes == 3)
    #expect(throws: ImageError.self) {
        try validateTar([TarFixtureEntry("../../host-escape", body: Data("bad".utf8))])
    }
    #expect(throws: ImageError.self) {
        try validateTar([
            TarFixtureEntry("same", body: Data("one".utf8)),
            TarFixtureEntry("same", body: Data("two".utf8)),
        ])
    }
    #expect(throws: ImageError.self) {
        try validateTar([TarFixtureEntry("device", type: 0x33)])
    }
    #expect(throws: ImageError.self) {
        try validateTar([TarFixtureEntry("link", type: 0x31, link: "../../host")])
    }
    #expect(throws: ImageError.self) {
        try validateTar([TarFixtureEntry("dir/.wh.item", body: Data("x".utf8))])
    }
    #expect(throws: ImageError.expansionLimit) {
        try validateTar(
            [TarFixtureEntry("large", body: Data("abc".utf8))],
            limits: ExtractionLimits(maximumExpandedBytes: 2))
    }
    #expect(throws: ImageError.expansionLimit) {
        try validateTar(
            [TarFixtureEntry("entry")], limits: ExtractionLimits(maximumEntries: 0))
    }
    #expect(throws: ImageError.preparationTimeout) {
        try validateTar(
            [TarFixtureEntry("late")], limits: ExtractionLimits(timeoutSeconds: 0))
    }
    #expect(throws: ImageError.self) {
        _ = try LayerCompression.mediaType("application/vnd.oci.image.layer.v1.tar+zstd")
    }
}

// L10E: the budget counts each layer's whole decompressed stream, which is
// what its scratch file holds, not only its files' bytes: data after a tar's
// end (here 64 KiB of zeros per layer, 3 bytes of files) is charged too.
@Test func theExpansionBudgetCountsWholeStreams() async throws {
    let root = try temporaryRoot("streams")
    defer { try? FileManager.default.removeItem(at: root) }
    var descriptors: [Int32] = []
    defer { descriptors.forEach { close($0) } }
    func layer(_ index: Int) throws -> ExtractionLayer {
        let archive = tarFixture([TarFixtureEntry("file-\(index)", body: Data("abc".utf8))]) + Data(count: 64 * 1024)
        let digest = "sha256:" + SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let url = root.appendingPathComponent("layer-\(index).tar")
        try archive.write(to: url)
        let input = open(url.path, O_RDONLY | O_CLOEXEC)
        let scratch = open(root.appendingPathComponent("scratch-\(index)").path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        try #require(input >= 0 && scratch >= 0)
        descriptors += [input, scratch]
        return ExtractionLayer(
            descriptor: OCIDescriptor(mediaType: "application/vnd.oci.image.layer.v1.tar", digest: digest,
                                      size: Int64(archive.count)),
            diffID: digest, inputDescriptor: input, scratchDescriptor: scratch)
    }
    let first = try layer(0), second = try layer(1)
    let limits = ExtractionLimits(maximumExpandedBytes: 100 * 1024)
    // One layer's stream (about 74 KiB) fits.
    let one = try await LayerExtractor.inspect(ExtractionPlan(layers: [first], outputBytes: 128 * 1024 * 1024, limits: limits))
    #expect(one.expandedBytes == 3)
    // Two do not, although their files total 6 bytes.
    await #expect(throws: ImageError.expansionLimit) {
        try await LayerExtractor.inspect(ExtractionPlan(layers: [first, second], outputBytes: 128 * 1024 * 1024, limits: limits))
    }
}

@Test func extractorClientEnforcesManagerDeadlineAndCancellation() async throws {
    let root = try temporaryRoot("extractor-timeout")
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("blocking-helper")
    try Data("#!/bin/sh\nexec /bin/sleep 5\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    // A shell script stands in for the extractor: unconfined (L04B2).
    let client = ExtractorClient(executable: executable, workingDirectory: root, confined: false)
    let immediate = ExtractionPlan(
        layers: [], outputBytes: 128 * 1024 * 1024,
        limits: ExtractionLimits(timeoutSeconds: 0))
    await #expect(throws: ImageError.preparationTimeout) {
        try await client.run(plan: immediate, descriptors: [], inspectOnly: true)
    }
    let delayed = ExtractionPlan(
        layers: [], outputBytes: 128 * 1024 * 1024,
        limits: ExtractionLimits(timeoutSeconds: 60))
    let task = Task { try await client.run(plan: delayed, descriptors: [], inspectOnly: true) }
    try await Task.sleep(for: .milliseconds(50)); task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

// MARK: W10A: the image's /etc/passwd and /etc/group across layers

private func userFiles(_ layers: [[TarFixtureEntry]]) throws -> ImageUserFiles? {
    let root = try temporaryRoot("users")
    defer { try? FileManager.default.removeItem(at: root) }
    var urls: [URL] = []
    for (index, entries) in layers.enumerated() {
        let url = root.appendingPathComponent("layer-\(index).tar")
        try tarFixture(entries).write(to: url)
        urls.append(url)
    }
    return try LayerExtractor.validateLayersForTesting(urls: urls).users
}

private let directory: UInt8 = 0x35, symlink: UInt8 = 0x32, hardlink: UInt8 = 0x31
private let basePasswd = "root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000::/home/app:/bin/sh\n"

@Test func userFilesFollowLayerOrderAndWhiteouts() throws {
    let base: [TarFixtureEntry] = [
        TarFixtureEntry("etc/", type: directory),
        TarFixtureEntry("etc/passwd", body: Data(basePasswd.utf8)),
        TarFixtureEntry("etc/group", body: Data("root:x:0:\napp:x:1000:\n".utf8)),
    ]
    #expect(try userFiles([base]) == ImageUserFiles(passwd: basePasswd, group: "root:x:0:\napp:x:1000:\n"))
    #expect(try userFiles([[TarFixtureEntry("bin/", type: directory)]]) == nil)

    // A later layer replaces one file and keeps the other.
    let replaced = try userFiles([base, [TarFixtureEntry("etc/passwd", body: Data("root:x:0:0::/r:/bin/sh\n".utf8))]])
    #expect(replaced?.passwd == "root:x:0:0::/r:/bin/sh\n" && replaced?.group == "root:x:0:\napp:x:1000:\n")
    // A whiteout removes; an opaque etc hides lower files but keeps its own.
    #expect(try userFiles([base, [TarFixtureEntry("etc/.wh.passwd")]])?.passwd == nil)
    #expect(try userFiles([base, [TarFixtureEntry("etc/.wh.group")]])?.group == nil)
    let opaque = try userFiles([base, [TarFixtureEntry("etc/passwd", body: Data("n:x:5:5::/n:/s\n".utf8)),
                                       TarFixtureEntry("etc/.wh..wh..opq")]])
    #expect(opaque == ImageUserFiles(passwd: "n:x:5:5::/n:/s\n", group: nil))
    #expect(try userFiles([base, [TarFixtureEntry(".wh.etc")]]) == nil)
    // etc replaced by a non-directory removes both.
    #expect(try userFiles([base, [TarFixtureEntry("etc", type: symlink, link: "private/etc")]]) == nil)
    // Re-added after removal.
    #expect(try userFiles([base, [TarFixtureEntry("etc/.wh.passwd")], [TarFixtureEntry("etc/passwd", body: Data("a:x:1:1::/a:/s\n".utf8))]])?.passwd
            == "a:x:1:1::/a:/s\n")
}

@Test func userFilesRefuseLinksOversizeAndInvalidText() throws {
    let base = [TarFixtureEntry("etc/passwd", body: Data(basePasswd.utf8))]
    #expect(try userFiles([base, [TarFixtureEntry("etc/passwd", type: symlink, link: "/elsewhere")]])?.passwd == nil)
    #expect(try userFiles([[TarFixtureEntry("etc/shadow", body: Data(basePasswd.utf8)),
                            TarFixtureEntry("etc/passwd", type: hardlink, link: "etc/shadow")]])?.passwd == nil)
    #expect(try userFiles([base, [TarFixtureEntry("etc/passwd/", type: directory)]])?.passwd == nil)
    let large = Data(repeating: 0x61, count: ImageUserFiles.maximumBytes + 1)
    #expect(try userFiles([base, [TarFixtureEntry("etc/passwd", body: large)]])?.passwd == nil)
    let limit = String(repeating: "a", count: ImageUserFiles.maximumBytes)
    #expect(try userFiles([[TarFixtureEntry("etc/passwd", body: Data(limit.utf8))]])?.passwd == limit)
    #expect(try userFiles([[TarFixtureEntry("etc/passwd", body: Data([0x72, 0x00, 0x0a]))]])?.passwd == nil)
    #expect(try userFiles([[TarFixtureEntry("etc/passwd", body: Data([0xff, 0xfe, 0x0a]))]])?.passwd == nil)
    // A leading "./" is the same path.
    #expect(try userFiles([[TarFixtureEntry("./etc/passwd", body: Data(basePasswd.utf8))]])?.passwd == basePasswd)
}

/// L01C5: a host with no credential store refuses as UNSUPPORTED_CAPABILITY.
@Test func unavailableCredentialStoreRefusesAsUnsupported() {
    let store = UnavailableRegistryCredentialStore()
    let refusal = ImageError.unsupportedCapability("registry credential store")
    #expect(throws: refusal) { _ = try store.load(id: "login") }
    #expect(throws: refusal) { _ = try store.delete(id: "login") }
    #expect(throws: refusal) {
        try store.store(RegistryCredential(id: "login", registry: "r.test", username: "u", secret: Data("s".utf8)))
    }
    #expect(ImageControlRoutes.errorCode(refusal) == "UNSUPPORTED_CAPABILITY")
}
