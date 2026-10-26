import Crypto
import KoalaSystem
import Foundation
import KoalaCore
import KoalaWorker

public enum WorkerSandboxError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidResource(String)

    public var description: String {
        switch self {
        case .invalidResource(let detail): "sandbox resource rejected: \(detail)"
        }
    }
}

/// A deny-default, per-run Seatbelt profile naming only that run's resources.
/// Adopted from F09; see docs/tasks/W05A2.md for each allowance.
public struct WorkerSandboxProfile: Equatable, Sendable {
    public let text: String

    public var sha256: String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func make(
        executable: URL, plan: WorkerLaunchPlan, runDirectory: URL,
        shares: [ShareGrantRecord]
    ) throws -> WorkerSandboxProfile {
        let worker = try resolved(executable.path, type: S_IFREG)
        let run = try resolved(runDirectory.path, type: S_IFDIR)
        var readOnly = [try resolved(plan.kernelPath, type: S_IFREG)]
        var readWrite: [String] = []
        for disk in plan.diskAttachments {
            let path = try resolved(disk.path, type: S_IFREG)
            if disk.readOnly { readOnly.append(path) } else { readWrite.append(path) }
        }

        var lines = [
            "(version 1)",
            "(deny default)",
            "(import \"system.sb\")",
            "(allow process-info*)",
            "(allow signal (target self))",
            "(allow process-exec (literal \(literal(worker))))",
            "(allow file-read* file-test-existence file-map-executable",
            "  (literal \(literal(worker))))",
            "(allow file-read* file-test-existence",
        ]
        lines += readOnly.map { "  (literal \(literal($0)))" }
        lines[lines.count - 1] += ")"
        // Writable images may be read and written in place but never
        // created, renamed or unlinked; only the run directory is fully writable.
        lines.append("(allow file-read* file-write-data file-test-existence")
        lines += readWrite.map { "  (literal \(literal($0)))" }
        lines[lines.count - 1] += ")"
        lines.append(
            "(allow file-read* file-write* file-test-existence (subpath \(literal(run))))")
        // The worker verifies its runtime root is an owned directory; that
        // needs metadata only, never listing or reading sibling runs.
        let runtimeRoot = try resolved(
            runDirectory.deletingLastPathComponent().path, type: S_IFDIR)
        lines.append("(allow file-read-metadata (literal \(literal(runtimeRoot))))")
        // VZ hands disk images to its separately sandboxed XPC service through
        // sandbox extensions and probes them with ioctls; both are limited to
        // these exact images, and only writable images may be written.
        lines.append("(allow file-ioctl file-issue-extension")
        lines += (readOnly + readWrite).map { "  (literal \(literal($0)))" }
        lines[lines.count - 1] += ")"
        lines += [
            "(allow mach-lookup",
            "  (global-name \"com.apple.Virtualization.VirtualMachine\")",
            "  (global-name \"com.apple.Virtualization.EventTap\")",
            "  (xpc-service-name \"com.apple.Virtualization.VirtualMachine\")",
            "  (xpc-service-name \"com.apple.Virtualization.EventTap\"))",
            "(allow generic-issue-extension",
            "  (extension-class \"com.apple.virtualization.extension.fuse\"))",
        ]
        for share in shares.sorted(by: { $0.destination < $1.destination }) {
            let source = try resolved(share.sourcePath, type: S_IFDIR)
            guard source == share.sourcePath else {
                throw WorkerSandboxError.invalidResource("share is not canonical: \(share.sourcePath)")
            }
            if share.readOnly {
                lines += [
                    "(allow file-read* file-test-existence (subpath \(literal(source))))",
                    "(allow file-issue-extension (require-all",
                    "  (extension-class \"com.apple.app-sandbox.read\")",
                    "  (subpath \(literal(source)))))",
                ]
            } else {
                lines += [
                    "(allow file-read* file-write* file-test-existence (subpath \(literal(source))))",
                    "(allow file-issue-extension (require-all",
                    "  (extension-class \"com.apple.app-sandbox.read\" \"com.apple.app-sandbox.read-write\")",
                    "  (subpath \(literal(source)))))",
                ]
            }
        }
        return WorkerSandboxProfile(text: lines.joined(separator: "\n") + "\n")
    }

    /// Writes the profile once with mode 0600 and returns its digest.
    public func write(to url: URL) throws -> String {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw WorkerSandboxError.invalidResource("create profile errno \(errno)")
        }
        defer { close(descriptor) }
        let data = Data(text.utf8)
        let written = data.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, fsync(descriptor) == 0 else {
            throw WorkerSandboxError.invalidResource("write profile")
        }
        return sha256
    }

    /// Resolves a path to the form the kernel matches, requiring the resolved
    /// and requested paths to name the same object of the expected type.
    static func resolved(_ path: String, type: mode_t) throws -> String {
        guard path.hasPrefix("/") else {
            throw WorkerSandboxError.invalidResource("relative path \(path)")
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else {
            throw WorkerSandboxError.invalidResource("unresolvable \(path)")
        }
        let real = String(cString: buffer)
        var requested = stat(), target = stat()
        guard stat(path, &requested) == 0, lstat(real, &target) == 0,
              requested.st_dev == target.st_dev, requested.st_ino == target.st_ino,
              target.st_mode & S_IFMT == type else {
            throw WorkerSandboxError.invalidResource("identity or type \(path)")
        }
        return real
    }

    static func literal(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
