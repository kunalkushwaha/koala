import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import KoalaCore
import KoalaSystem

/// The signed index of a release folder (R01B).
public struct ReleaseIndex: Codable, Equatable {
    public static let fileName = "release.json"
    public static let signatureName = "release.json.sig"

    public struct Runtime: Codable, Equatable {
        public let digest: String
        public let family: String
    }

    public struct File: Codable, Equatable {
        public let path: String
        public let sha256: String
        public let sizeBytes: Int64
    }

    public var schemaVersion: Int = 1
    public let version: String
    public let keyId: String
    public let provenanceSHA256: String
    public let runtimes: [String: Runtime]
    public let catalogs: [String: String]
    public let files: [File]
}

/// Canonical JSON: sorted keys, no whitespace, unescaped slashes (the form
/// the runtime and catalog parsers require).
enum ReleaseJSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try BoundedJSON.object(data) as? [String: Any] else {
            throw ReleaseError.invalid("expected a JSON object")
        }
        return object
    }
}

/// The signature envelope the runtime and catalog stores accept.
enum ReleaseSignature {
    struct Envelope: Codable {
        var schemaVersion = 1
        var algorithm = "ed25519"
        let keyId: String
        let payloadSHA256: String
        let signatureBase64: String
    }

    static func sign(_ payload: Data, key: Curve25519.Signing.PrivateKey, keyID: String) throws -> Data {
        try ReleaseJSON.encode(Envelope(
            keyId: keyID, payloadSHA256: ReleaseFiles.sha256(payload),
            signatureBase64: try key.signature(for: payload).base64EncodedString()))
    }

    static func verify(_ envelope: Data, payload: Data, trust: [String: Data]) throws -> String {
        guard let parsed = try? JSONDecoder().decode(Envelope.self, from: envelope),
              parsed.schemaVersion == 1, parsed.algorithm == "ed25519",
              (try? ReleaseJSON.encode(parsed)) == envelope,
              let signature = Data(base64Encoded: parsed.signatureBase64) else {
            throw ReleaseError.verification("malformed release signature")
        }
        guard parsed.payloadSHA256 == ReleaseFiles.sha256(payload) else {
            throw ReleaseError.verification("the release index changed after it was signed")
        }
        guard let raw = trust[parsed.keyId],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: payload) else {
            throw ReleaseError.verification("release index is not signed by a trusted key")
        }
        return parsed.keyId
    }
}

/// W15: a detached signature of any file (the template index), in the
/// envelope above. Refuses to overwrite `output`.
public enum DetachedSignature {
    public static let maximumBytes: Int64 = 16 << 20

    /// Returns the signed file's SHA-256.
    public static func sign(input: URL, output: URL, key: Curve25519.Signing.PrivateKey, keyID: String) throws -> String {
        let payload = try ReleaseFiles.read(input, maximumBytes: maximumBytes)
        try ReleaseFiles.write(try ReleaseSignature.sign(payload, key: key, keyID: keyID), to: output)
        return ReleaseFiles.sha256(payload)
    }
}

/// Owner-only files and directories, as the runtime stores require.
enum ReleaseFiles {
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 8 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// S02A2B1: the contents of a file, refused when it holds more than
    /// `maximumBytes` (checked on the open file, then while reading).
    static func read(_ url: URL, maximumBytes: Int64) throws -> Data {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw ReleaseError.invalid("open \(url.lastPathComponent): errno \(errno)") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw ReleaseError.invalid("\(url.lastPathComponent) is not a regular file")
        }
        guard Int64(status.st_size) <= maximumBytes,
              let data = try handle.read(upToCount: Int(maximumBytes) + 1), Int64(data.count) <= maximumBytes else {
            throw ReleaseError.invalid("\(url.lastPathComponent) is larger than \(maximumBytes) bytes")
        }
        return data
    }

    static func size(_ url: URL) throws -> Int64 {
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw ReleaseError.invalid("not a regular file: \(url.path)")
        }
        return Int64(status.st_size)
    }

    static func directory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST, chmod(url.path, 0o700) == 0 else {
            throw ReleaseError.invalid("cannot create \(url.path): errno \(errno)")
        }
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == geteuid() else {
            throw ReleaseError.invalid("\(url.path) is not an owned directory")
        }
    }

    static func write(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ReleaseError.invalid("cannot create \(url.path): errno \(errno)") }
        defer { close(descriptor) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = systemWrite(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { throw ReleaseError.invalid("write \(url.path): errno \(errno)") }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw ReleaseError.invalid("fsync \(url.path)") }
    }

    /// An APFS clone (no data copy) with owner-only mode. L05A: on Linux a
    /// clone where the file system can (XFS, btrfs), else a sparse copy (ext4).
    static func clone(_ source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        let cloned = clonefile(source.path, destination.path, 0)
        #else
        let cloned = cloneOrSparseCopy(source.path, destination.path).result
        #endif
        guard cloned == 0, chmod(destination.path, 0o600) == 0 else {
            throw ReleaseError.invalid("cannot clone \(source.path): errno \(errno)")
        }
    }

    /// Every regular file below `root` except the index and its signature,
    /// sorted by path. Anything else (links, devices) is an error.
    static func listing(_ root: URL) throws -> [ReleaseIndex.File] {
        let base = root.standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(atPath: base) else {
            throw ReleaseError.invalid("cannot list \(base)")
        }
        var files: [ReleaseIndex.File] = []
        while let relative = walker.nextObject() as? String {
            let url = URL(fileURLWithPath: base).appendingPathComponent(relative)
            var status = stat()
            guard lstat(url.path, &status) == 0 else { throw ReleaseError.invalid("lstat \(relative)") }
            switch status.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFREG:
                if relative == ReleaseIndex.fileName || relative == ReleaseIndex.signatureName { continue }
                files.append(.init(path: relative, sha256: try sha256(url), sizeBytes: Int64(status.st_size)))
            default: throw ReleaseError.invalid("unexpected file type: \(relative)")
            }
        }
        return files.sorted { $0.path < $1.path }
    }
}

#if canImport(Darwin)
private let systemWrite = Darwin.write
#else
private let systemWrite = Glibc.write
#endif
