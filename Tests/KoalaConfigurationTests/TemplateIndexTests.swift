import Crypto
import KoalaSystem
import Foundation
import Testing
@testable import KoalaConfiguration

// W15: the signed template index, its envelope, the cache that keeps a
// verified copy, and which template a name means.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func canonical(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
}

/// R01B's envelope, as `koala-runtime` writes it.
private func envelope(_ payload: Data, _ key: Curve25519.Signing.PrivateKey, keyID: String = "test-key",
                      change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
    var fields: [String: Any] = [
        "schemaVersion": 1, "algorithm": "ed25519", "keyId": keyID,
        "payloadSHA256": TemplateIndex.sha256(payload),
        "signatureBase64": try key.signature(for: payload).base64EncodedString(),
    ]
    change(&fields)
    return try canonical(fields)
}

private struct Published {
    let index: Data
    let signature: Data
    let files: [String: Data]   // path → bytes
}

private let key = Curve25519.Signing.PrivateKey()
private let trust = ["test-key": key.publicKey.rawRepresentation]

/// The Hermes template as another version, name or format.
private func hermesFile(version: Int = 2, name: String = "hermes", format: Int = 1) throws -> Data {
    var object = try #require(JSONSerialization.jsonObject(
        with: Data(contentsOf: root.appendingPathComponent("examples/hermes/template.json"))) as? [String: Any])
    object["version"] = version; object["name"] = name; object["format"] = format
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

/// A signed index of `files` (kind, name, version, bytes), with `change`
/// applied to the index object before it is signed.
private func publish(serial: Int = 7, _ files: [(String, String, Int, Data)],
                     change: (inout [String: Any]) -> Void = { _ in }) throws -> Published {
    var object: [String: Any] = ["schemaVersion": 1, "serial": serial, "templates": files.map { kind, name, version, data in
        ["kind": kind, "name": name, "version": version, "path": "templates/\(kind)/\(name).json",
         "sha256": TemplateIndex.sha256(data)] as [String: Any]
    }]
    change(&object)
    let index = try canonical(object)
    return Published(index: index, signature: try envelope(index, key),
                     files: Dictionary(files.map { ("templates/\($0.0)/\($0.1).json", $0.3) }, uniquingKeysWith: { first, _ in first }))
}

private func standard() throws -> Published {
    try publish([("vm", "hermes", 2, try hermesFile()), ("policy", "openai", 3, Data(#"{"a":1}"#.utf8))])
}

private func failure(_ body: () throws -> Any) -> ConfigurationError? {
    do { _ = try body(); return nil } catch let error as ConfigurationError { return error } catch { return nil }
}

private func scratch() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w15-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func snapshot(_ published: Published, mirror: TemplateMirror) throws -> TemplateMirror.Snapshot {
    let index = try mirror.verifyFetched(index: published.index, signature: published.signature)
    return try TemplateMirror.Snapshot(index: index, indexData: published.index, signature: published.signature,
                                       files: Dictionary(uniqueKeysWithValues: index.entries.map { ($0, published.files[$0.path]!) }))
}

@Test func aSignedIndexVerifiesAndParses() throws {
    let published = try standard()
    let index = try TemplateIndex.verify(index: published.index, signature: published.signature, trust: trust)
    #expect(index.serial == 7 && index.keyID == "test-key")
    #expect(index.entries.map(\.path) == ["templates/vm/hermes.json", "templates/policy/openai.json"])
    #expect(index.entries.map(\.version) == [2, 3])
    for entry in index.entries { try TemplateIndex.check(published.files[entry.path]!, against: entry) }
    // An empty index is valid: it adds nothing.
    let empty = try publish([])
    #expect(try TemplateIndex.verify(index: empty.index, signature: empty.signature, trust: trust).entries.isEmpty)
}

@Test func theSignatureIsCheckedStrictly() throws {
    let published = try standard()
    func refused(_ index: Data, _ signature: Data, trust: [String: Data] = trust) -> String? {
        failure { try TemplateIndex.verify(index: index, signature: signature, trust: trust) }?.code
    }
    let untrusted = "TEMPLATE_INDEX_UNTRUSTED"
    // A changed payload, another key, an unknown key ID, and no trust at all.
    var changed = published.index; changed[changed.count - 2] ^= 1
    #expect(refused(changed, published.signature) == untrusted)
    let stranger = Curve25519.Signing.PrivateKey()
    #expect(refused(published.index, try envelope(published.index, stranger)) == untrusted)
    #expect(refused(published.index, try envelope(published.index, key, keyID: "other-key")) == untrusted)
    #expect(refused(published.index, published.signature, trust: [:]) == untrusted)
    // The right key ID with another key's bytes in the trust.
    #expect(refused(published.index, published.signature,
                    trust: ["test-key": stranger.publicKey.rawRepresentation]) == untrusted)
    // A digest that names other bytes, though the signature is good.
    #expect(refused(published.index, try envelope(published.index, key) { $0["payloadSHA256"] = String(repeating: "0", count: 64) })
            == untrusted)
    // The envelope's form: canonical only, version 1, ed25519, no extra keys, real base64.
    let pretty = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: published.signature),
                                            options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    #expect(refused(published.index, pretty) == untrusted)
    #expect(refused(published.index, published.signature + Data("\n".utf8)) == untrusted)
    #expect(refused(published.index, try envelope(published.index, key) { $0["algorithm"] = "ed448" }) == untrusted)
    #expect(refused(published.index, try envelope(published.index, key) { $0["schemaVersion"] = 2 }) == untrusted)
    #expect(refused(published.index, try envelope(published.index, key) { $0["note"] = "x" }) == untrusted)
    #expect(refused(published.index, try envelope(published.index, key) { $0["signatureBase64"] = "not base64!" }) == untrusted)
    #expect(refused(published.index, Data(repeating: 0x20, count: TemplateIndex.maximumSignatureBytes + 1)) == untrusted)
    // The bounds come before the signature.
    let large = Data(repeating: 0x20, count: TemplateIndex.maximumBytes + 1)
    #expect(refused(large, try envelope(large, key)) == "TEMPLATE_INDEX_INVALID")
}

@Test func aSignedIndexMustStillParseStrictly() throws {
    func refused(serial: Int = 7, files: [(String, String, Int, Data)] = [("vm", "hermes", 2, Data("x".utf8))],
                 _ change: @escaping (inout [String: Any]) -> Void) throws -> String? {
        let published = try publish(serial: serial, files, change: change)
        return failure { try TemplateIndex.verify(index: published.index, signature: published.signature, trust: trust) }?.pointer
    }
    func entry(_ change: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
        { object in
            var entries = object["templates"] as! [[String: Any]]
            change(&entries[0]); object["templates"] = entries
        }
    }
    // The serial.
    for serial in [0, -1, Int(Int32.max) + 1] { #expect(try refused(serial: serial) { _ in } == "/serial") }
    #expect(try refused { $0["serial"] = "7" } == "/serial")
    #expect(try refused { $0["serial"] = 7.5 } == "/serial")
    // The document.
    #expect(try refused { $0["schemaVersion"] = 2 } == "/schemaVersion")
    #expect(try refused { $0["extra"] = true } == "")
    #expect(try refused { $0["templates"] = nil } == "")
    #expect(try refused { $0["templates"] = "hermes" } == "/templates")
    let many = (0...TemplateIndex.maximumEntries).map { ("policy", "p\($0)", 1, Data("x".utf8)) }
    #expect(try refused(files: many) { _ in } == "/templates")
    // Each entry.
    #expect(try refused(files: [("vm", "hermes", 2, Data("x".utf8)), ("vm", "hermes", 3, Data("y".utf8))]) { _ in } == "/templates/1")
    #expect(try refused(entry { $0["kind"] = "script" }) == "/templates/0/kind")
    #expect(try refused(entry { $0["extra"] = 1 }) == "/templates/0")
    #expect(try refused(entry { $0["sha256"] = nil }) == "/templates/0")
    for name in ["..", ".hidden", "Hermes", "a/b", "", String(repeating: "a", count: 65), "hermes\u{0}"] {
        #expect(try refused(entry { $0["name"] = name; $0["path"] = "templates/vm/\(name).json" }) == "/templates/0/name", "\(name)")
    }
    for version in [0, 10_001] { #expect(try refused(entry { $0["version"] = version }) == "/templates/0/version") }
    for path in ["templates/policy/hermes.json", "templates/vm/../vm/hermes.json", "/templates/vm/hermes.json",
                 "templates/vm/hermes.JSON", "templates/vm/other.json"] {
        #expect(try refused(entry { $0["path"] = path }) == "/templates/0/path", "\(path)")
    }
    for digest in [String(repeating: "A", count: 64), String(repeating: "0", count: 63), String(repeating: "g", count: 64)] {
        #expect(try refused(entry { $0["sha256"] = digest }) == "/templates/0/sha256", "\(digest)")
    }
    // A duplicate key, signed: the strict parser refuses it.
    let duplicate = Data(#"{"schemaVersion":1,"serial":7,"serial":8,"templates":[]}"#.utf8)
    #expect(failure { try TemplateIndex.verify(index: duplicate, signature: try envelope(duplicate, key), trust: trust) }?
        .code == "TEMPLATE_INDEX_INVALID")
}

@Test func filesMustMatchTheirEntries() throws {
    let published = try standard()
    let index = try TemplateIndex.verify(index: published.index, signature: published.signature, trust: trust)
    var files = Dictionary(uniqueKeysWithValues: index.entries.map { ($0, published.files[$0.path]!) })
    _ = try TemplateMirror.Snapshot(index: index, indexData: published.index, signature: published.signature, files: files)
    files[index.entries[0]]!.append(0x20)
    #expect(failure { try TemplateMirror.Snapshot(index: index, indexData: published.index, signature: published.signature,
                                                  files: files) }?.code == "TEMPLATE_FILE_INVALID")
    files[index.entries[0]] = nil
    #expect(failure { try TemplateMirror.Snapshot(index: index, indexData: published.index, signature: published.signature,
                                                  files: files) }?.message == "templates/vm/hermes.json is missing.")
}

@Test func theCacheIsStoredPrivatelyAndCheckedAgainOnEveryRead() throws {
    let base = try scratch()
    defer { try? FileManager.default.removeItem(at: base) }
    let mirror = TemplateMirror(directory: base.appendingPathComponent("Koala/templates"), trust: trust)
    #expect(try mirror.load() == nil && mirror.cachedSerial() == nil)

    let published = try standard()
    try mirror.store(try snapshot(published, mirror: mirror))
    let loaded = try #require(try mirror.load())
    #expect(loaded.index.serial == 7 && loaded.files.count == 2)
    var status = stat()
    for (path, mode) in [("", 0o700), ("/vm", 0o700), ("/index.json", 0o600), ("/vm/hermes.json", 0o600),
                         ("/policy/openai.json", 0o600)] {
        #expect(lstat(mirror.directory.path + path, &status) == 0 && Int(status.st_mode & 0o777) == mode, "\(path)")
    }
    // No staging directory is left beside it.
    #expect(try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("Koala").path) == ["templates"])

    // Tampering on disk is found on the next read.
    let file = mirror.directory.appendingPathComponent("vm/hermes.json")
    let original = try Data(contentsOf: file)
    try (original + Data(" ".utf8)).write(to: file)
    #expect(failure { try mirror.load() }?.code == "TEMPLATE_FILE_INVALID")
    try original.write(to: file)
    _ = try #require(try mirror.load())
    let indexFile = mirror.directory.appendingPathComponent("index.json")
    let indexData = try Data(contentsOf: indexFile)
    try (indexData + Data(" ".utf8)).write(to: indexFile)
    #expect(failure { try mirror.load() }?.code == "TEMPLATE_INDEX_UNTRUSTED")
    try indexData.write(to: indexFile)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: base.appendingPathComponent("elsewhere"))
    #expect(failure { try mirror.load() }?.code == "TEMPLATE_CACHE_INVALID")
    try FileManager.default.removeItem(at: file)
    try original.write(to: file)
    // Another key's koala doesn't accept this cache.
    #expect(failure { try TemplateMirror(directory: mirror.directory, trust: [:]).load() }?.code == "TEMPLATE_INDEX_UNTRUSTED")
}

@Test func anUpdateNeverGoesBackAndReplacesTheWholeCache() throws {
    let base = try scratch()
    defer { try? FileManager.default.removeItem(at: base) }
    let mirror = TemplateMirror(directory: base.appendingPathComponent("templates"), trust: trust)
    try mirror.store(try snapshot(try standard(), mirror: mirror))
    #expect(mirror.cachedSerial() == 7)

    // A lower serial is refused before any file is fetched; the same serial is accepted.
    let older = try publish(serial: 6, [("vm", "hermes", 9, try hermesFile(version: 9))])
    #expect(failure { try mirror.verifyFetched(index: older.index, signature: older.signature) }?.code == "TEMPLATE_INDEX_OLDER")
    _ = try mirror.verifyFetched(index: try standard().index, signature: try standard().signature)

    // A newer index replaces everything: a template it no longer lists is gone.
    let newer = try publish(serial: 8, [("vm", "hermes", 3, try hermesFile(version: 3))])
    try mirror.store(try snapshot(newer, mirror: mirror))
    let loaded = try #require(try mirror.load())
    #expect(loaded.index.serial == 8 && loaded.index.entries.map(\.name) == ["hermes"])
    #expect(!FileManager.default.fileExists(atPath: mirror.directory.appendingPathComponent("policy/openai.json").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["templates"])

    // A cache that isn't a directory of yours is refused, and left alone.
    let linked = TemplateMirror(directory: base.appendingPathComponent("linked"), trust: trust)
    try FileManager.default.createSymbolicLink(at: linked.directory, withDestinationURL: mirror.directory)
    #expect(failure { try linked.store(try snapshot(newer, mirror: linked)) }?.code == "TEMPLATE_CACHE_INVALID")
    #expect(failure { try linked.load() }?.code == "TEMPLATE_CACHE_INVALID")
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: base.path)) == ["templates", "linked"])
}

@Test func downloadedTemplatesParseAsTheIndexSays() throws {
    let base = try scratch()
    defer { try? FileManager.default.removeItem(at: base) }
    let mirror = TemplateMirror(directory: base.appendingPathComponent("templates"), trust: trust)
    let future = try hermesFile(version: 1, name: "future", format: 2)
    let published = try publish([("vm", "hermes", 2, try hermesFile()), ("vm", "future", 1, future)])
    let parsed = try snapshot(published, mirror: mirror).parsed(.vm, VMTemplate.parse) { ($0.name, $0.version) }
    #expect(parsed.templates.keys.sorted() == ["hermes"] && parsed.templates["hermes"]?.version == 2)
    #expect(parsed.skipped.map(\.entry.name) == ["future"] && parsed.skipped[0].reason.contains("/format"))
    #expect(try snapshot(published, mirror: mirror).parsed(.policy, VMTemplate.parse) { ($0.name, $0.version) }.templates.isEmpty)

    // A file that parses as another version than its entry: the publication is wrong.
    let wrong = try publish([("vm", "hermes", 5, try hermesFile(version: 2))])
    #expect(failure { try snapshot(wrong, mirror: mirror).parsed(.vm, VMTemplate.parse) { ($0.name, $0.version) } }?
        .message == "templates/vm/hermes.json is hermes v2, not v5 as the index says.")
}

@Test func aDownloadedTemplateIsUsedOnlyWhenItIsNewer() {
    let builtIn = ["hermes": 1, "openai": 2]
    let chosen = TemplatePrecedence.choose(builtIn: builtIn, downloaded: ["hermes": 2, "openai": 2, "pi": 1]) { $0 }
    #expect(chosen.mapValues(\.template) == ["hermes": 2, "openai": 2, "pi": 1])
    #expect(chosen.mapValues(\.downloaded) == ["hermes": true, "openai": false, "pi": true])
    let older = TemplatePrecedence.choose(builtIn: builtIn, downloaded: ["openai": 1]) { $0 }
    #expect(older["openai"]?.template == 2 && older["openai"]?.downloaded == false)
}

#if os(Linux)
/// L21 (#509): on Linux the templates live in Koala's XDG data folder, the
/// default install root (so `--purge` removes them), never under `~/Library`.
@Test func linuxKeepsDownloadedTemplatesInKoalasDataFolder() {
    let directory = TemplateMirror.standardDirectory
    #expect(directory == UserDataDirectory.koala().appendingPathComponent("templates", isDirectory: true))
    #expect(!directory.path.contains("/Library/"))
}
#endif
