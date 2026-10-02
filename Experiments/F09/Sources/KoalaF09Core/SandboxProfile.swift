import Darwin
import Foundation

public struct F09SeatbeltProfile: Sendable {
  public let text: String

  public static func make(
    workerExecutable: URL,
    kernel: URL,
    initialFilesystem: URL,
    baseFilesystem: URL,
    writableDisk: URL,
    bootLog: URL,
    readOnlyShare: URL,
    writableShare: URL,
    temporaryDirectory: URL
  ) throws -> F09SeatbeltProfile {
    let worker = try canonicalFile(workerExecutable)
    let kernel = try canonicalFile(kernel)
    let initialFilesystem = try canonicalFile(initialFilesystem)
    let baseFilesystem = try canonicalFile(baseFilesystem)
    let writableDisk = try canonicalFile(writableDisk)
    let bootLog = try canonicalFile(bootLog)
    let readOnly = try canonicalDirectory(readOnlyShare)
    let writable = try canonicalDirectory(writableShare)
    let temporary = try canonicalDirectory(temporaryDirectory)
    let workerBundle = worker
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()

    let profile = """
    (version 1)
    (deny default)
    (import "system.sb")

    (allow process-info*)
    (allow signal (target self))
    (allow process-exec
      (literal \(stringLiteral(worker.path))))
    (allow file-read* file-test-existence file-map-executable
      (subpath \(stringLiteral(workerBundle.path))))
    (allow file*
      (literal \(stringLiteral(kernel.path)))
      (literal \(stringLiteral(initialFilesystem.path)))
      (literal \(stringLiteral(baseFilesystem.path)))
      (literal \(stringLiteral(writableDisk.path)))
      (literal \(stringLiteral(bootLog.path)))
      (subpath \(stringLiteral(readOnly.path)))
      (subpath \(stringLiteral(writable.path)))
      (subpath \(stringLiteral(temporary.path))))
    (allow file-read* file-test-existence
      (literal \(stringLiteral(kernel.path)))
      (literal \(stringLiteral(initialFilesystem.path)))
      (literal \(stringLiteral(baseFilesystem.path)))
      (literal \(stringLiteral(writableDisk.path)))
      (literal \(stringLiteral(bootLog.path)))
      (subpath \(stringLiteral(readOnly.path)))
      (subpath \(stringLiteral(writable.path)))
      (subpath \(stringLiteral(temporary.path))))
    (allow file-write* file-test-existence
      (literal \(stringLiteral(writableDisk.path)))
      (literal \(stringLiteral(bootLog.path)))
      (subpath \(stringLiteral(writable.path)))
      (subpath \(stringLiteral(temporary.path))))
    (allow mach-lookup
      (global-name "com.apple.Virtualization.VirtualMachine")
      (global-name "com.apple.Virtualization.EventTap")
      (xpc-service-name "com.apple.Virtualization.VirtualMachine")
      (xpc-service-name "com.apple.Virtualization.EventTap"))
    (allow generic-issue-extension
      (extension-class "com.apple.virtualization.extension.fuse"))
    (allow file-issue-extension
      (require-all
        (extension-class "com.apple.app-sandbox.read")
        (subpath \(stringLiteral(readOnly.path)))))
    (allow file-issue-extension
      (require-all
        (extension-class "com.apple.app-sandbox.read" "com.apple.app-sandbox.read-write")
        (subpath \(stringLiteral(writable.path)))))
    """
    return F09SeatbeltProfile(text: profile + "\n")
  }

  public func write(to url: URL) throws {
    let data = Data(text.utf8)
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw F09Error.system("create Seatbelt profile", errno) }
    defer { close(descriptor) }
    try F09JSON.writeAll(data, descriptor: descriptor)
  }

  private static func canonicalDirectory(_ url: URL) throws -> URL {
    try canonical(url, expectedType: S_IFDIR)
  }

  private static func canonicalFile(_ url: URL) throws -> URL {
    try canonical(url, expectedType: S_IFREG)
  }

  private static func canonical(_ url: URL, expectedType: mode_t) throws -> URL {
    guard url.path.hasPrefix("/") else {
      throw F09Error.invalid("sandbox resource path must be absolute")
    }
    let standardized = url.standardizedFileURL
    let resolved = standardized.resolvingSymlinksInPath()
    guard standardized.path == resolved.path else {
      throw F09Error.invalid("sandbox grant root may not be a symlink: \(url.path)")
    }
    var pathStatus = stat()
    var linkStatus = stat()
    guard stat(resolved.path, &pathStatus) == 0, lstat(resolved.path, &linkStatus) == 0 else {
      throw F09Error.system("stat sandbox resource", errno)
    }
    guard pathStatus.st_dev == linkStatus.st_dev, pathStatus.st_ino == linkStatus.st_ino,
      pathStatus.st_mode & S_IFMT == expectedType,
      linkStatus.st_mode & S_IFMT == expectedType
    else {
      throw F09Error.invalid("sandbox resource identity or type mismatch: \(url.path)")
    }
    return resolved
  }

  private static func stringLiteral(_ value: String) -> String {
    let escaped = value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(escaped)\""
  }
}
