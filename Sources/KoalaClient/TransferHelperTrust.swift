import KoalaSystem
import Foundation

/// W09A2B: the host transfer helper `cp` runs. It reads and writes the
/// user's files, so it must be a regular executable owned by the user or
/// root that nobody else can replace: neither it nor its directory may be
/// group- or world-writable.
public enum TransferHelperTrust {
    public enum Refusal: Error, Equatable, Sendable {
        case missing(String)
        case untrusted(String)
    }

    /// `explicit`, or `koala-transfer` beside the real path of `executable`.
    public static func locate(explicit: String?, executable: String) throws -> URL {
        let path: String
        if let explicit {
            path = explicit.hasPrefix("/") ? explicit
                : FileManager.default.currentDirectoryPath + "/" + explicit
        } else {
            guard let resolved = realpath(executable, nil) else {
                throw Refusal.missing("cannot resolve the koala executable")
            }
            defer { free(resolved) }
            path = URL(fileURLWithPath: String(cString: resolved)).deletingLastPathComponent()
                .appendingPathComponent("koala-transfer").path
        }
        try check(path)
        return URL(fileURLWithPath: path)
    }

    public static func check(_ path: String, uid: uid_t = geteuid()) throws {
        var file = stat()
        guard lstat(path, &file) == 0 else { throw Refusal.missing("no transfer helper at \(path)") }
        guard (file.st_mode & S_IFMT) == S_IFREG else {
            throw Refusal.untrusted("\(path) is not a regular file")
        }
        guard file.st_uid == uid || file.st_uid == 0 else {
            throw Refusal.untrusted("\(path) is owned by another user")
        }
        guard file.st_mode & 0o022 == 0 else {
            throw Refusal.untrusted("\(path) is writable by group or others")
        }
        guard file.st_mode & 0o100 != 0 else { throw Refusal.untrusted("\(path) is not executable") }
        var directory = stat()
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard stat(parent, &directory) == 0, directory.st_uid == uid || directory.st_uid == 0,
              directory.st_mode & 0o022 == 0 else {
            throw Refusal.untrusted("the directory of \(path) is writable by others or owned by another user")
        }
    }
}
