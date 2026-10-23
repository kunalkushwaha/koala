// L08F3 (from L06B): a program's identity on Linux, which has no code
// signatures: `sha256:<64 lowercase hex>` of its file, as the installer takes
// it from the verified `install.json` (L06F). The worker's (L06B) and, since
// L08F3, koala-net's, the extractor's and the broker's are checked against
// the opened file at each spawn.
import Crypto
import Foundation
import KoalaSystem

public struct ExecutableIdentityError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum ExecutableIdentity {
    /// Throws unless `path` is an absolute path to a regular file (no
    /// symbolic link), owned by this user, not group- or world-writable,
    /// executable, whose contents hash to `identifier`.
    public static func verify(path: String, identifier: String) throws {
        guard let expected = digest(identifier), path.hasPrefix("/") else {
            throw ExecutableIdentityError("identifier or path")
        }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ExecutableIdentityError("open errno \(errno)") }
        defer { close(descriptor) }
        var info = stat()
        let url = URL(fileURLWithPath: path)
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IXUSR != 0,
              url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else {
            throw ExecutableIdentityError("unsafe executable")
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ExecutableIdentityError("read errno \(errno)") }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
        let observed = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard observed == expected else { throw ExecutableIdentityError("digest mismatch") }
    }

    /// The hex digest of a `sha256:<64 lowercase hex>` identifier.
    public static func digest(_ identifier: String) -> String? {
        guard identifier.hasPrefix("sha256:") else { return nil }
        let hex = String(identifier.dropFirst(7))
        guard hex.utf8.count == 64,
              hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return hex
    }
}
