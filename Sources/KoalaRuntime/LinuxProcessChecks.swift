#if os(Linux)
import Crypto
import Foundation
import Glibc
import KoalaSystem

/// L06B: a process's start identity on Linux, `BOOT_ID:STARTTIME`. The start
/// time is `/proc/<pid>/stat` field 22 (clock ticks since boot), fixed when
/// the process starts; the boot ID keeps an identity recorded before a reboot
/// from matching a process after it. `nil` when the process does not exist.
public struct LinuxWorkerProcessIdentityReader: WorkerProcessIdentityReading {
    private let proc: String

    /// `proc` is the procfs mount; tests pass a fixture tree.
    public init(proc: String = "/proc") { self.proc = proc }

    public func identity(pid: Int32) throws -> String? {
        guard pid > 0 else { return nil }
        let stat: String
        switch LinuxProcFile.read("\(proc)/\(pid)/stat") {
        case .contents(let value): stat = value
        case .absent: return nil
        case .failed(let code): throw RuntimeProcessError.process("process identity read errno \(code)")
        }
        guard let start = Self.startTime(stat: stat) else {
            throw RuntimeProcessError.process("process identity unreadable")
        }
        guard case .contents(let boot) = LinuxProcFile.read("\(proc)/sys/kernel/random/boot_id"),
              let bootID = Self.bootID(boot) else {
            throw RuntimeProcessError.process("boot identity unavailable")
        }
        return "\(bootID):\(start)"
    }

    /// Field 22 of a `/proc/<pid>/stat` line. `comm` (field 2) may hold
    /// spaces and parentheses, so fields are counted after the last `)`.
    static func startTime(stat: String) -> UInt64? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
        // After `)`: field 3 (state) is index 0, so field 22 is index 19.
        guard fields.count > 19, fields[19].allSatisfy(\.isASCII),
              let value = UInt64(fields[19].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return value
    }

    static func bootID(_ contents: String) -> String? {
        let value = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 36,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || $0 == 45 }) else {
            return nil
        }
        return value
    }
}

/// L06B: Linux has no code signatures, so the worker's code identity is the
/// SHA-256 of its executable: `sha256:<64 lowercase hex>`, which the
/// installer takes from the verified `install.json` (L06F). The file checks
/// are macOS's; then the opened descriptor is hashed and compared.
public struct DigestWorkerExecutableVerifier: WorkerExecutableVerifying {
    public init() {}

    public func verify(executable: URL, identifier: String) throws {
        guard let expected = Self.digest(identifier), executable.path.hasPrefix("/") else {
            throw RuntimeProcessError.codeIdentity("identifier or path")
        }
        let descriptor = open(executable.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.codeIdentity("open errno \(errno)")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IXUSR != 0,
              executable.resolvingSymlinksInPath().path == executable.standardizedFileURL.path else {
            throw RuntimeProcessError.codeIdentity("unsafe executable")
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw RuntimeProcessError.codeIdentity("read errno \(errno)") }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
        let observed = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard observed == expected else {
            throw RuntimeProcessError.codeIdentity("digest mismatch")
        }
    }

    /// The hex digest of a `sha256:<64 lowercase hex>` identifier.
    static func digest(_ identifier: String) -> String? {
        guard identifier.hasPrefix("sha256:") else { return nil }
        let hex = String(identifier.dropFirst(7))
        guard hex.utf8.count == 64,
              hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return hex
    }
}

/// A small procfs read: the contents, "no such process or file", or errno.
enum LinuxProcFile {
    case contents(String)
    case absent
    case failed(Int32)

    static func read(_ path: String, limit: Int = 1 << 16) -> LinuxProcFile {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            return errno == ENOENT || errno == ESRCH ? .absent : .failed(errno)
        }
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while bytes.count <= limit {
            let count = buffer.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            // A process that exits while its file is read gives ESRCH.
            guard count >= 0 else { return errno == ESRCH ? .absent : .failed(errno) }
            if count == 0 { return .contents(String(decoding: bytes, as: UTF8.self)) }
            bytes += buffer[0..<count]
        }
        return .failed(EFBIG)
    }
}
#endif
