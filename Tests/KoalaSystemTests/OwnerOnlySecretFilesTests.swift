// L06D1: the owner-only file secret store: round trips, names, atomic
// replace, and every refusal (modes, owners, links, corrupt items).
import Foundation
@_spi(Testing) import KoalaSecretFiles
import KoalaSystem
import Testing

private func temporaryParent() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06d1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private struct Store {
    let parent: URL
    var root: URL { parent.appendingPathComponent("secrets") }
    var namespace: URL { root.appendingPathComponent("test.v1") }
    /// The key lives apart from the data, as `~/.config/koala/secret.key` does.
    var key: URL { parent.appendingPathComponent("config/secret.key") }
    var files: OwnerOnlySecretFiles { files("test.v1") }
    func files(_ namespace: String) -> OwnerOnlySecretFiles {
        OwnerOnlySecretFiles(root: root.path, namespace: namespace, keyPath: key.path)
    }
    init() throws { parent = try temporaryParent() }
    func item(_ name: String) throws -> URL { namespace.appendingPathComponent(try OwnerOnlySecretFiles.fileNameForTesting(name)) }
    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
    }
    func remove() {
        chmod(namespace.path, 0o700); chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: parent)
    }
}

private let one = OwnerOnlySecretFiles.Item(metadata: Data("{\"a\":1}".utf8), secret: Data("s3cret".utf8))
private let two = OwnerOnlySecretFiles.Item(metadata: Data("{\"a\":2}".utf8), secret: Data([0, 255, 10, 13]))

@Test func itemsRoundTripReplaceAndDelete() throws {
    let store = try Store(); defer { store.remove() }
    #expect(throws: OwnerOnlySecretFiles.Failure.notFound) { _ = try store.files.load(name: "token") }
    #expect(try store.files.delete(name: "token") == false)  // nothing created yet
    try store.files.replace(name: "token", one)
    #expect(try store.files.load(name: "token") == one)
    try store.files.replace(name: "token", two)
    // A new instance (a manager restart) reads what the last one wrote.
    #expect(try OwnerOnlySecretFiles(root: store.root.path, namespace: "test.v1", keyPath: store.key.path)
            .load(name: "token") == two)
    #expect(try store.mode(store.root) == 0o700 && store.mode(store.namespace) == 0o700)
    #expect(try store.mode(store.item("token")) == 0o600)
    #expect(try store.files.delete(name: "token") == true)
    #expect(try store.files.delete(name: "token") == false)
    #expect(throws: OwnerOnlySecretFiles.Failure.notFound) { _ = try store.files.load(name: "token") }
    // Namespaces are separate.
    try store.files.replace(name: "token", one)
    #expect(throws: OwnerOnlySecretFiles.Failure.notFound) {
        _ = try store.files("other.v1").load(name: "token")
    }
}

@Test func namesBecomeSafeDistinctFileNames() throws {
    #expect(try OwnerOnlySecretFiles.fileNameForTesting("api-key_1") == "api-key_1")
    #expect(try OwnerOnlySecretFiles.fileNameForTesting("a.b") == "a~b")
    #expect(try OwnerOnlySecretFiles.fileNameForTesting("a~b") == "a%7Eb")
    #expect(try OwnerOnlySecretFiles.fileNameForTesting("../x/y") == "~~%2Fx%2Fy")
    #expect(try OwnerOnlySecretFiles.fileNameForTesting(".tmp-1") == "~tmp-1")
    #expect(try OwnerOnlySecretFiles.fileNameForTesting(String(repeating: "a", count: 255)).count == 255)
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try OwnerOnlySecretFiles.fileNameForTesting("") }
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) {
        _ = try OwnerOnlySecretFiles.fileNameForTesting(String(repeating: "/", count: 86))
    }
    let store = try Store(); defer { store.remove() }
    for name in ["a.b", "a~b", "registry.example:5000/user", "../escape"] { try store.files.replace(name: name, one) }
    let names = try FileManager.default.contentsOfDirectory(atPath: store.namespace.path).sorted()
    #expect(names == ["~~%2Fescape", "a%7Eb", "a~b", "registry~example%3A5000%2Fuser"].sorted())
    #expect(!FileManager.default.fileExists(atPath: store.parent.appendingPathComponent("escape").path))
}

@Test func unsafeDirectoriesAndItemsAreRefusedAndLeftAlone() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    for (url, mode) in [(store.root, 0o750), (store.root, 0o701), (store.namespace, 0o755)] {
        #expect(chmod(url.path, mode_t(mode)) == 0)
        #expect(throws: OwnerOnlySecretFiles.Failure.self) { _ = try store.files.load(name: "token") }
        #expect(throws: OwnerOnlySecretFiles.Failure.self) { try store.files.replace(name: "token", two) }
        #expect(try store.mode(url) == mode, "never repaired")
        #expect(chmod(url.path, 0o700) == 0)
    }
    let item = try store.item("token")
    for mode in [0o644, 0o640, 0o400, 0o700] {
        #expect(chmod(item.path, mode_t(mode)) == 0)
        #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("item is not a regular 0600 file owned by this user")) {
            _ = try store.files.load(name: "token")
        }
    }
    #expect(chmod(item.path, 0o600) == 0)
    #expect(try store.files.load(name: "token") == one)
}

@Test func linksAreRefused() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    let elsewhere = store.parent.appendingPathComponent("elsewhere")
    try Data("x".utf8).write(to: elsewhere)
    #expect(chmod(elsewhere.path, 0o600) == 0)
    #expect(symlink(elsewhere.path, try store.item("linked").path) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("item is a symbolic link")) { _ = try store.files.load(name: "linked") }
    // Deleting a link removes the link, never its target.
    #expect(try store.files.delete(name: "linked") == true)
    #expect(FileManager.default.fileExists(atPath: elsewhere.path))

    // A linked namespace or root.
    let real = store.parent.appendingPathComponent("real")
    try FileManager.default.moveItem(at: store.namespace, to: real)
    #expect(symlink(real.path, store.namespace.path) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("test.v1 is not a directory")) { _ = try store.files.load(name: "token") }
    #expect(throws: OwnerOnlySecretFiles.Failure.self) { try store.files.replace(name: "token", two) }
    try FileManager.default.removeItem(at: store.namespace)
    try FileManager.default.moveItem(at: real, to: store.namespace)
    let realRoot = store.parent.appendingPathComponent("real-root")
    try FileManager.default.moveItem(at: store.root, to: realRoot)
    #expect(symlink(realRoot.path, store.root.path) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secrets is not a directory")) { _ = try store.files.load(name: "token") }
}

@Test func corruptOrOversizedItemsAreInvalid() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    let item = try store.item("token")
    for body in [Data("not json".utf8), Data("{\"schemaVersion\":1,\"metadata\":\"\",\"secret\":\"\"}".utf8),
                 Data(repeating: 0x20, count: OwnerOnlySecretFiles.maximumItemBytes + 1)] {
        let handle = try FileHandle(forWritingTo: item)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: body); try handle.close()
        #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try store.files.load(name: "token") }
    }
}

@Test func aMissingParentOrUnwritableStoreFailsWithoutChanges() throws {
    let missing = OwnerOnlySecretFiles(root: "/nonexistent-\(UUID().uuidString)/secrets", namespace: "test.v1",
                                       keyPath: "/nonexistent-\(UUID().uuidString)/config/secret.key")
    #expect(throws: OwnerOnlySecretFiles.Failure.io(ENOENT)) { try missing.replace(name: "token", one) }
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret store path")) {
        try OwnerOnlySecretFiles(root: "relative", namespace: "test.v1", keyPath: "/tmp/k").replace(name: "token", one)
    }
    guard geteuid() != 0 else { return }  // root ignores the read-only mode
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    #expect(chmod(store.namespace.path, 0o500) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.io(EACCES)) { try store.files.replace(name: "token", two) }
    #expect(try store.files.load(name: "token") == one, "the old item is intact")
}

/// A crash mid-write leaves a temporary file; the item is untouched and the
/// next write removes it.
@Test func staleTemporaryFilesAreIgnoredAndRemoved() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    let stale = store.namespace.appendingPathComponent(".tmp-crashed")
    try Data("half".utf8).write(to: stale)
    #expect(try store.files.load(name: "token") == one)
    try store.files.replace(name: "other", two)
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.namespace.path).sorted() == ["other", "token"])
}

// MARK: Encryption (user, 2026-10-21: "AES-GCM, separate key file")

@Test func itemsAreSealedAndTheKeyIsMadeOnce() throws {
    let store = try Store(); defer { store.remove() }
    #expect(!FileManager.default.fileExists(atPath: store.key.path))
    let canary = OwnerOnlySecretFiles.Item(metadata: Data("meta-canary".utf8), secret: Data("l06d1-secret-canary".utf8))
    try store.files.replace(name: "token", canary)
    let onDisk = try Data(contentsOf: store.item("token"))
    for plain in ["l06d1-secret-canary", "meta-canary"] {
        #expect(onDisk.range(of: Data(plain.utf8)) == nil, "\(plain) on disk")
        #expect(onDisk.range(of: Data(plain.utf8).base64EncodedData()) == nil, "\(plain) base64 on disk")
    }
    #expect(try store.mode(store.key) == 0o600 && store.mode(store.key.deletingLastPathComponent()) == 0o700)
    let key = try Data(contentsOf: store.key)
    #expect(key.count == 32)
    try store.files.replace(name: "other", one)
    #expect(try Data(contentsOf: store.key) == key, "the key is made once")
    #expect(try store.files.load(name: "token") == canary)
    // Two writes of the same item differ (a fresh nonce each time).
    try store.files.replace(name: "token", canary)
    #expect(try Data(contentsOf: store.item("token")) != onDisk)
}

@Test func aWrongOrMissingKeyIsRefusedAndNeverReplaced() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    let key = try Data(contentsOf: store.key)
    // Another key cannot open the item.
    try Data(repeating: 7, count: 32).write(to: store.key)
    #expect(chmod(store.key.path, 0o600) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try store.files.load(name: "token") }
    // A missing key with items present is refused, and no new key is made.
    try FileManager.default.removeItem(at: store.key)
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret key missing")) { _ = try store.files.load(name: "token") }
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret key missing")) { try store.files.replace(name: "new", one) }
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret key missing")) { try store.files("other.v1").replace(name: "x", one) }
    #expect(!FileManager.default.fileExists(atPath: store.key.path))
    // A key of the wrong size, mode or kind.
    for (body, mode) in [(Data(repeating: 1, count: 31), 0o600), (key, 0o644), (key, 0o400)] {
        try? FileManager.default.removeItem(at: store.key)
        try body.write(to: store.key)
        #expect(chmod(store.key.path, mode_t(mode)) == 0)
        #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret key is not a 32-byte 0600 file owned by this user")) {
            _ = try store.files.load(name: "token")
        }
    }
    try FileManager.default.removeItem(at: store.key)
    let elsewhere = store.parent.appendingPathComponent("key-elsewhere")
    try key.write(to: elsewhere)
    #expect(symlink(elsewhere.path, store.key.path) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.unsafe("secret key is a symbolic link")) { _ = try store.files.load(name: "token") }
    // The right key again opens it.
    try FileManager.default.removeItem(at: store.key)
    try key.write(to: store.key)
    #expect(chmod(store.key.path, 0o600) == 0)
    #expect(try store.files.load(name: "token") == one)
}

@Test func aTamperedOrMovedItemDoesNotOpen() throws {
    let store = try Store(); defer { store.remove() }
    try store.files.replace(name: "token", one)
    try store.files.replace(name: "other", two)
    // Moved under another name, or another namespace: authentication fails.
    let token = try Data(contentsOf: store.item("token"))
    let other = try store.item("other")
    try FileManager.default.removeItem(at: other)
    try token.write(to: other)
    #expect(chmod(other.path, 0o600) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try store.files.load(name: "other") }
    try store.files("second.v1").replace(name: "token", two)
    let second = store.root.appendingPathComponent("second.v1/token")
    try FileManager.default.removeItem(at: second)
    try token.write(to: second)
    #expect(chmod(second.path, 0o600) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try store.files("second.v1").load(name: "token") }
    // One flipped bit in the sealed bytes.
    var record = try JSONSerialization.jsonObject(with: token) as! [String: Any]
    var sealed = Data(base64Encoded: record["sealed"] as! String)!
    sealed[sealed.count / 2] ^= 1
    record["sealed"] = sealed.base64EncodedString()
    let item = try store.item("token")
    try FileManager.default.removeItem(at: item)
    try JSONSerialization.data(withJSONObject: record).write(to: item)
    #expect(chmod(item.path, 0o600) == 0)
    #expect(throws: OwnerOnlySecretFiles.Failure.invalid) { _ = try store.files.load(name: "token") }
}
