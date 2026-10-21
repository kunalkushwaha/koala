#if !canImport(Security)
import Crypto
import Foundation
import Glibc

/// L05A: the Ed25519 release signing key on Linux, in an owner-only file
/// (the user's decision for `koala-release-2`, 2026-10-22). Keys live in
/// `$XDG_DATA_HOME/koala-release-signing/` (default
/// `~/.local/share/koala-release-signing/`), outside Koala's own data so an
/// uninstall's purge never reaches them: a 0700 directory of
/// `<key-id>.ed25519` files, each the raw 32-byte key, mode 0600. A key is
/// created exclusively and never overwritten; one that is not a private
/// regular file of the user's, of exactly 32 bytes, is refused.
public struct ReleaseKeyFiles {
    public static let directoryName = "koala-release-signing"
    static let suffix = ".ed25519"

    let directory: URL

    public static var defaultDirectory: URL {
        let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share").path
        return URL(fileURLWithPath: data).appendingPathComponent(directoryName)
    }

    /// `path` selects another key directory (tests, or a removable disk).
    public init(path: String? = nil) throws {
        directory = path.map { URL(fileURLWithPath: $0) } ?? Self.defaultDirectory
    }

    public static func validKeyID(_ keyID: String) -> Bool { ReleaseKeyID.isValid(keyID) }

    /// Creates a new key; refuses if one with this ID exists.
    public func create(keyID: String) throws -> Curve25519.Signing.PublicKey {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        try prepareDirectory()
        let key = Curve25519.Signing.PrivateKey()
        let path = file(keyID).path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw ReleaseKeyError.exists }
            throw ReleaseKeyError.file("cannot create \(path): \(String(cString: strerror(errno)))")
        }
        let raw = [UInt8](key.rawRepresentation)
        let written = raw.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        let synced = fsync(descriptor) == 0
        close(descriptor)
        guard written == raw.count, synced else {
            unlink(path)
            throw ReleaseKeyError.file("cannot write \(path)")
        }
        return key.publicKey
    }

    public func signingKey(keyID: String) throws -> Curve25519.Signing.PrivateKey {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        try checkDirectory()
        let path = file(keyID).path
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw ReleaseKeyError.notFound }
            if errno == ELOOP { throw ReleaseKeyError.unsafe("\(path) is a symbolic link") }
            throw ReleaseKeyError.file("cannot open \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ReleaseKeyError.unsafe("\(path) is not a regular file")
        }
        guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw ReleaseKeyError.unsafe("\(path) is not private to the user")
        }
        guard info.st_size == 32 else { throw ReleaseKeyError.invalidKey }
        var raw = [UInt8](repeating: 0, count: 33)
        let count = raw.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, 33) }
        defer { for index in raw.indices { raw[index] = 0 } }
        guard count == 32, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw[0..<32]) else {
            throw ReleaseKeyError.invalidKey
        }
        return key
    }

    public func exists(keyID: String) throws -> Bool {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        var info = stat()
        if lstat(file(keyID).path, &info) == 0 { return true }
        guard errno == ENOENT else { throw ReleaseKeyError.file("cannot read \(file(keyID).path)") }
        return false
    }

    /// Test cleanup only: removes the key with this ID.
    @_spi(Testing) public func delete(keyID: String) throws {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        guard unlink(file(keyID).path) == 0 || errno == ENOENT else {
            throw ReleaseKeyError.file("cannot remove \(file(keyID).path)")
        }
    }

    func file(_ keyID: String) -> URL { directory.appendingPathComponent(keyID + Self.suffix) }

    /// Creates the directory (0700, the parents as usual) or checks it.
    private func prepareDirectory() throws {
        let parent = directory.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            do { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) } catch {
                throw ReleaseKeyError.file("cannot create \(parent.path)")
            }
        }
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw ReleaseKeyError.file("cannot create \(directory.path): \(String(cString: strerror(errno)))")
        }
        try checkDirectory()
    }

    /// The directory itself, not a link, the user's, with no group or other bits.
    private func checkDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { throw ReleaseKeyError.notFound }
            throw ReleaseKeyError.file("cannot read \(directory.path)")
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw ReleaseKeyError.unsafe("\(directory.path) is not a directory private to the user")
        }
    }
}
#endif
