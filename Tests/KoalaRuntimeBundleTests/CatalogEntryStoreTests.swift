import Crypto
import KoalaSystem
import Foundation
import Testing

/// L06G1: the contract fixtures are written for linux/arm64. This host reads
/// them with its own guest platform (unchanged on an ARM64 host).
private func hostData(contentsOf url: URL) throws -> Data {
    let data = try Data(contentsOf: url)
    guard HostPlatform.guest != "linux/arm64" else { return data }
    return Data(String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest).utf8)
}
@testable import KoalaRuntimeBundle

private let catalogRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private struct CatalogSignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private final class CatalogFixture {
    let root: URL
    let keyID = "catalog-test-key"
    let key = Curve25519.Signing.PrivateKey()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03c2c2a-catalog-\(UUID().uuidString.lowercased())")
        try directory(root)
        try directory(root.appendingPathComponent("catalogs"))
        try directory(root.appendingPathComponent("catalogs/sha256"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var trust: RuntimeTrustStore {
        get throws {
            try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation])
        }
    }

    func store(limits: CatalogEntryLimits = .init()) throws -> CatalogEntryStore {
        try CatalogEntryStore(root: root, trustStore: trust, limits: limits)
    }

    @discardableResult
    func publish(_ manifest: Data) throws -> String {
        let digest = "sha256:" + sha256(manifest)
        let entry = root.appendingPathComponent("catalogs/sha256/\(digest.dropFirst(7))")
        try directory(entry)
        try file(entry.appendingPathComponent("manifest.json"), manifest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try file(entry.appendingPathComponent("signature.json"), try encoder.encode(
            CatalogSignatureEnvelope(
                keyId: keyID, payloadSHA256: String(digest.dropFirst(7)),
                signatureBase64: try key.signature(for: manifest).base64EncodedString())))
        return digest
    }

    func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw CatalogEntryError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private func catalogContractInstance() throws -> Data {
    let wrapper = try #require(JSONSerialization.jsonObject(
        with: hostData(contentsOf: catalogRepositoryRoot.appendingPathComponent(
            "docs/contracts/fixtures/manifests/valid/catalog-full.json")))
        as? [String: Any])
    return try JSONSerialization.data(
        withJSONObject: try #require(wrapper["instance"]),
        options: [.sortedKeys, .withoutEscapingSlashes])
}

private func catalogError(_ body: () throws -> Void) -> CatalogEntryError? {
    do { try body(); return nil }
    catch let error as CatalogEntryError { return error }
    catch { return nil }
}

@Test func verifiesCanonicalSignedCatalogEntryFromFrozenContract() throws {
    let fixture = try CatalogFixture()
    let digest = try fixture.publish(catalogContractInstance())
    let entry = try fixture.store().verify(digest: digest)

    #expect(entry.digest == digest)
    #expect(entry.keyID == fixture.keyID)
    #expect(entry.manifest.catalogId == "full-linux-arm64-v1")
    #expect(entry.manifest.catalogVersion == 1)
    #expect(entry.manifest.profile == .full)
    #expect(entry.manifest.resources == CatalogResources(
        vcpus: 2, memoryMiB: 1024, diskMiB: 8192))
    #expect(entry.manifest.provenance.packageLockSHA256 ==
        "cf7ac2957295a5d5cdbe9e7758661cc902fca9e90797ea56c1d36cdb12bd5ddb")
}

@Test func rejectsCatalogAddressCanonicalSignatureAndLimitFailures() throws {
    let fixture = try CatalogFixture()
    let manifest = try catalogContractInstance()
    let digest = try fixture.publish(manifest)
    let entry = fixture.root.appendingPathComponent(
        "catalogs/sha256/\(digest.dropFirst(7))")

    let object = try JSONSerialization.jsonObject(with: manifest)
    let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
    try FileManager.default.removeItem(at: entry.appendingPathComponent("manifest.json"))
    try fixture.file(entry.appendingPathComponent("manifest.json"), pretty)
    #expect(catalogError { _ = try fixture.store().verify(digest: digest) } == .corrupt)

    let other = try CatalogFixture()
    let otherDigest = try other.publish(manifest)
    let untrusted = try RuntimeTrustStore(keys: [
        "other": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
    ])
    #expect(catalogError {
        _ = try CatalogEntryStore(root: other.root, trustStore: untrusted)
            .verify(digest: otherDigest)
    } == .untrusted)
    #expect(catalogError {
        _ = try other.store(limits: CatalogEntryLimits(maximumManifestBytes: 32))
            .verify(digest: otherDigest)
    } == .resourceExhausted)
    #expect(catalogError {
        _ = try other.store().verify(
            digest: "sha256:" + String(repeating: "0", count: 64))
    } == .notFound)

    let badSignature = try CatalogFixture()
    let badSignatureDigest = try badSignature.publish(manifest)
    let badSignatureURL = badSignature.root.appendingPathComponent(
        "catalogs/sha256/\(badSignatureDigest.dropFirst(7))/signature.json")
    var signatureObject = try #require(JSONSerialization.jsonObject(
        with: Data(contentsOf: badSignatureURL)) as? [String: Any])
    signatureObject["signatureBase64"] = Data(repeating: 0, count: 64).base64EncodedString()
    let invalidSignatureBytes = try JSONSerialization.data(
        withJSONObject: signatureObject,
        options: [.sortedKeys, .withoutEscapingSlashes])
    try FileManager.default.removeItem(at: badSignatureURL)
    try badSignature.file(badSignatureURL, invalidSignatureBytes)
    #expect(catalogError {
        _ = try badSignature.store().verify(digest: badSignatureDigest)
    } == .untrusted)
    try FileManager.default.removeItem(at: badSignatureURL)
    try badSignature.file(badSignatureURL, Data("{".utf8))
    #expect(catalogError {
        _ = try badSignature.store().verify(digest: badSignatureDigest)
    } == .corrupt)

    var excessiveMemory = try #require(JSONSerialization.jsonObject(
        with: manifest) as? [String: Any])
    var resources = try #require(excessiveMemory["resources"] as? [String: Any])
    resources["memoryMiB"] = 131_073
    excessiveMemory["resources"] = resources
    let excessiveMemoryBytes = try JSONSerialization.data(
        withJSONObject: excessiveMemory,
        options: [.sortedKeys, .withoutEscapingSlashes])
    let excessiveMemoryDigest = try other.publish(excessiveMemoryBytes)
    #expect(catalogError {
        _ = try other.store().verify(digest: excessiveMemoryDigest)
    } == .corrupt)
}

@Test func rejectsCatalogUnknownFieldsAndSymlinkedHierarchy() throws {
    let fixture = try CatalogFixture()
    var object = try #require(JSONSerialization.jsonObject(
        with: catalogContractInstance()) as? [String: Any])
    object["unexpected"] = true
    let changed = try JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    let digest = try fixture.publish(changed)
    #expect(catalogError { _ = try fixture.store().verify(digest: digest) } == .corrupt)

    let replacement = try CatalogFixture()
    let outside = replacement.root.appendingPathComponent("outside")
    try replacement.directory(outside)
    try FileManager.default.removeItem(
        at: replacement.root.appendingPathComponent("catalogs/sha256"))
    guard symlink(outside.path, replacement.root.appendingPathComponent("catalogs/sha256").path)
            == 0 else {
        Issue.record("could not create hierarchy symlink")
        return
    }
    #expect(catalogError {
        _ = try replacement.store().verify(digest: digest)
    } == .corrupt)
}
