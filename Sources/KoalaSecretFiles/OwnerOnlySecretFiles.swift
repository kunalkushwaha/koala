import Crypto
import Foundation
import KoalaSystem
#if canImport(Security)
import Security
#endif

/// L06D1 (ADR 0006 D5): secrets in owner-only files, the Linux store where no
/// Secret Service runs. A root directory (0700) holds one directory per
/// namespace (0700), which holds one file per item (0600), named by the
/// item's name (`fileName`). File permissions keep other users out, and the
/// helpers' sandboxes never grant the root.
///
/// Each item is sealed with AES-GCM (user, 2026-10-21) under a 32-byte key
/// kept in its own 0600 file outside the data directory, with its namespace
/// and name authenticated. That protects copies of the data directory and
/// deleted items, not a process running as the user (which can read both).
/// The key is made only while the store holds no items.
///
/// Parents are opened for lookup only (`O_PATH` on Linux, L06D3a), so a
/// sandbox needs a grant for the root and the key's directory, not above.
/// Every open starts from the root with `O_NOFOLLOW`; a directory or file
/// with the wrong owner, type or mode is refused, never repaired. Replace is
/// atomic (temporary file, `fsync`, `renameat`, directory `fsync`).
public struct OwnerOnlySecretFiles: SecretItemStoring {
    public enum Failure: Error, Equatable, Sendable {
        case notFound
        /// The store is not safe to use: wrong owner, mode, type, or a link.
        case unsafe(String)
        /// A file call failed (errno).
        case io(Int32)
        /// The item is not a valid record, or is too large.
        case invalid
        /// L06D2: the Secret Service could not be used (no library, bus or
        /// service; a locked keyring; no answer in time), with its reason.
        case service(String)
    }

    public struct Item: Equatable, Sendable {
        public let metadata: Data
        public let secret: Data
        public init(metadata: Data, secret: Data) { self.metadata = metadata; self.secret = secret }
    }

    public static let maximumItemBytes = 1 << 20
    private static let temporaryPrefix = ".tmp-"

    public static let keyBytes = 32

    public let root: String
    public let namespace: String
    public let keyPath: String

    /// `root` and `keyPath` must be absolute; their parents' parents must
    /// exist. `namespace` is a plain directory name such as `guest-secret.v1`.
    public init(root: String, namespace: String, keyPath: String) {
        self.root = root
        self.namespace = namespace
        self.keyPath = keyPath
    }

    // MARK: Operations

    public func replace(name: String, _ item: Item) throws {
        let file = try Self.fileName(name)
        try checkPaths()
        let key = try loadKey(create: true)
        let directory = try namespaceDirectory(create: true)
        defer { close(directory) }
        let record = try seal(item, name: name, key: key)
        guard record.count <= Self.maximumItemBytes else { throw Failure.invalid }
        removeStaleTemporaries(directory)
        let temporary = Self.temporaryPrefix + UUID().uuidString.lowercased()
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.io(errno) }
        var written = false
        defer { if !written { unlinkat(directory, temporary, 0) } }
        do {
            defer { close(descriptor) }
            guard fchmod(descriptor, 0o600) == 0 else { throw Failure.io(errno) }
            try record.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw Failure.io(errno) }
                    offset += count
                }
            }
            guard fsync(descriptor) == 0 else { throw Failure.io(errno) }
        }
        guard renameat(directory, temporary, directory, file) == 0 else { throw Failure.io(errno) }
        written = true
        _ = fsync(directory)
    }

    public func load(name: String) throws -> Item {
        let file = try Self.fileName(name)
        try checkPaths()
        let directory = try namespaceDirectory(create: false)
        defer { close(directory) }
        let descriptor = openat(directory, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw Failure.notFound }
            if errno == ELOOP { throw Failure.unsafe("item is a symbolic link") }
            throw Failure.io(errno)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw Failure.io(errno) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(), status.st_mode & 0o777 == 0o600 else {
            throw Failure.unsafe("item is not a regular 0600 file owned by this user")
        }
        guard status.st_size <= off_t(Self.maximumItemBytes) else { throw Failure.invalid }
        var data = Data(count: Int(status.st_size))
        let count = data.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        guard count == Int(status.st_size) else { throw count < 0 ? Failure.io(errno) : Failure.invalid }
        return try unseal(data, name: name, key: try loadKey(create: false))
    }

    @discardableResult
    public func delete(name: String) throws -> Bool {
        let file = try Self.fileName(name)
        try checkPaths()
        let directory: Int32
        do { directory = try namespaceDirectory(create: false) } catch Failure.notFound { return false }
        defer { close(directory) }
        var status = stat()
        if fstatat(directory, file, &status, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Failure.io(errno) }
            return false
        }
        guard status.st_mode & S_IFMT == S_IFREG || status.st_mode & S_IFMT == S_IFLNK else {
            throw Failure.unsafe("item is not a file")
        }
        guard unlinkat(directory, file, 0) == 0 else {
            if errno == ENOENT { return false }
            throw Failure.io(errno)
        }
        _ = fsync(directory)
        return true
    }

    // MARK: Directories

    /// The namespace directory, opened from the root without following
    /// links, after checking both. `create` makes missing ones 0700.
    /// The configured paths are absolute and the namespace a plain name.
    private func checkPaths() throws {
        guard root.hasPrefix("/"), keyPath.hasPrefix("/"), !namespace.isEmpty, !namespace.contains("/"),
              !namespace.hasPrefix(".") else {
            throw Failure.unsafe("secret store path")
        }
    }

    private func namespaceDirectory(create: Bool) throws -> Int32 {
        try checkPaths()
        let rootURL = URL(fileURLWithPath: root)
        let parent = openDirectoryForLookup(rootURL.deletingLastPathComponent().path)
        guard parent >= 0 else { throw Failure.io(errno) }
        defer { close(parent) }
        let rootDescriptor = try Self.directory(parent, rootURL.lastPathComponent, create: create)
        defer { close(rootDescriptor) }
        return try Self.directory(rootDescriptor, namespace, create: create)
    }

    private static func directory(_ parent: Int32, _ name: String, create: Bool) throws -> Int32 {
        if create && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw Failure.io(errno) }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw Failure.notFound }
            if errno == ELOOP || errno == ENOTDIR { throw Failure.unsafe("\(name) is not a directory") }
            throw Failure.io(errno)
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
            close(descriptor)
            throw Failure.unsafe("\(name) is not a directory only this user can use")
        }
        return descriptor
    }

    private func removeStaleTemporaries(_ directory: Int32) {
        for name in Self.entries(directory) where name.hasPrefix(Self.temporaryPrefix) { unlinkat(directory, name, 0) }
    }

    // MARK: Records

    /// `fileName`, for tests.
    @_spi(Testing) public static func fileNameForTesting(_ name: String) throws -> String { try fileName(name) }

    /// The item's file name: `A-Z a-z 0-9 _ -` as they are, `.` as `~`,
    /// any other byte as `%XX`. One-to-one, never starts with `.` (so never
    /// hidden or temporary), and a 128-byte named-secret name stays 128.
    static func fileName(_ name: String) throws -> String {
        var output = ""
        for byte in name.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122, 95, 45: output.append(Character(UnicodeScalar(byte)))
            case 46: output.append("~")
            default: output += String(format: "%%%02X", byte)
            }
        }
        guard !output.isEmpty, output.utf8.count <= 255 else { throw Failure.invalid }
        return output
    }

    /// The file's record: AES-GCM's combined nonce, ciphertext and tag.
    private struct Record: Codable {
        let schemaVersion: Int
        let sealed: Data
    }

    /// What is sealed.
    private struct Plain: Codable {
        let metadata: Data
        let secret: Data
    }

    /// Binds a sealed item to its namespace and name.
    private func authenticated(_ name: String) -> Data {
        Data("koala-secret\u{0}\(namespace)\u{0}\(name)".utf8)
    }

    private func seal(_ item: Item, name: String, key: SymmetricKey) throws -> Data {
        do {
            let plain = try JSONEncoder().encode(Plain(metadata: item.metadata, secret: item.secret))
            let box = try AES.GCM.seal(plain, using: key, authenticating: authenticated(name))
            guard let combined = box.combined else { throw Failure.invalid }
            return try JSONEncoder().encode(Record(schemaVersion: 2, sealed: combined))
        } catch let failure as Failure { throw failure } catch { throw Failure.invalid }
    }

    private func unseal(_ data: Data, name: String, key: SymmetricKey) throws -> Item {
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schemaVersion == 2,
              let box = try? AES.GCM.SealedBox(combined: record.sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: authenticated(name)),
              let item = try? JSONDecoder().decode(Plain.self, from: plain) else {
            throw Failure.invalid
        }
        return Item(metadata: item.metadata, secret: item.secret)
    }

    // MARK: The key

    /// The store's key. Missing: made (`create`) only while the store holds
    /// no items; otherwise refused, since a new key could read none of them.
    private func loadKey(create: Bool) throws -> SymmetricKey {
        guard keyPath.hasPrefix("/") else { throw Failure.unsafe("secret key path") }
        let keyURL = URL(fileURLWithPath: keyPath)
        let grandparent = openDirectoryForLookup(keyURL.deletingLastPathComponent().deletingLastPathComponent().path)
        guard grandparent >= 0 else { throw Failure.io(errno) }
        defer { close(grandparent) }
        let directory: Int32
        do {
            directory = try Self.directory(grandparent, keyURL.deletingLastPathComponent().lastPathComponent, create: create)
        } catch Failure.notFound { throw Failure.unsafe("secret key missing") }
        defer { close(directory) }
        let name = keyURL.lastPathComponent
        var descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 && errno == ENOENT {
            guard create, try storeIsEmpty() else { throw Failure.unsafe("secret key missing") }
            var bytes = [UInt8](repeating: 0, count: Self.keyBytes)
            defer { secureZero(&bytes, bytes.count) }
            // L06D4: `secureRandom` is Linux-only; macOS uses the Security call.
            #if canImport(Security)
            let random = bytes.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) == errSecSuccess
            }
            #else
            let random = bytes.withUnsafeMutableBytes { secureRandom($0) }
            #endif
            guard random else { throw Failure.io(EIO) }
            let made = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if made >= 0 {
                defer { close(made) }
                guard fchmod(made, 0o600) == 0, write(made, bytes, bytes.count) == bytes.count, fsync(made) == 0 else {
                    let saved = errno
                    unlinkat(directory, name, 0)
                    throw Failure.io(saved)
                }
                _ = fsync(directory)
            } else if errno != EEXIST {
                throw Failure.io(errno)
            }  // EEXIST: another writer made it first; read theirs.
            descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { throw Failure.unsafe("secret key missing") }
            if errno == ELOOP { throw Failure.unsafe("secret key is a symbolic link") }
            throw Failure.io(errno)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(),
              status.st_mode & 0o777 == 0o600, status.st_size == off_t(Self.keyBytes) else {
            throw Failure.unsafe("secret key is not a 32-byte 0600 file owned by this user")
        }
        var bytes = [UInt8](repeating: 0, count: Self.keyBytes)
        defer { secureZero(&bytes, bytes.count) }
        guard read(descriptor, &bytes, bytes.count) == Self.keyBytes else { throw Failure.io(errno) }
        return SymmetricKey(data: bytes)
    }

    /// True when no namespace under the root holds an item (temporary files
    /// are not items). A missing root is empty.
    private func storeIsEmpty() throws -> Bool {
        let rootURL = URL(fileURLWithPath: root)
        let parent = openDirectoryForLookup(rootURL.deletingLastPathComponent().path)
        guard parent >= 0 else { return errno == ENOENT }
        defer { close(parent) }
        let rootDescriptor: Int32
        do { rootDescriptor = try Self.directory(parent, rootURL.lastPathComponent, create: false) }
        catch Failure.notFound { return true }
        defer { close(rootDescriptor) }
        for namespace in Self.entries(rootDescriptor) where !namespace.hasPrefix(".") {
            let directory = try Self.directory(rootDescriptor, namespace, create: false)
            defer { close(directory) }
            if Self.entries(directory).contains(where: { !$0.hasPrefix(".") }) { return false }
        }
        return true
    }

    private static func entries(_ directory: Int32) -> [String] {
        let copy = dup(directory)
        guard copy >= 0, let stream = fdopendir(copy) else { if copy >= 0 { close(copy) }; return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
