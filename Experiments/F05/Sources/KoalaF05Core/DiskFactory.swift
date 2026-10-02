#if os(macOS)
  import Darwin
  import Foundation
  import KoalaF02Core

  public enum F05DiskFactory {
    public static func createTemplate(at url: URL, capacityBytes: UInt64) throws
      -> F05DiskMetrics
    {
      if FileManager.default.fileExists(atPath: url.path) {
        return try metrics(url)
      }
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      let staging = stagingURL(for: url, operationID: "template")
      try? FileManager.default.removeItem(at: staging)
      do {
        try F02Filesystem.createBlank(at: staging, capacityBytes: capacityBytes, journaled: false)
        _ = try F02Filesystem.inspect(staging)
        try chmod(staging, mode: 0o444)
        try FileManager.default.moveItem(at: staging, to: url)
        return try metrics(url)
      } catch {
        try? FileManager.default.removeItem(at: staging)
        throw map(error, operation: "create template")
      }
    }

    public static func prepare(
      strategy: F05CreationStrategy,
      template: URL,
      destination: URL,
      capacityBytes: UInt64,
      operationID: String = UUID().uuidString
    ) throws -> F05Preparation {
      guard !FileManager.default.fileExists(atPath: destination.path) else {
        throw F05DiskError.destinationExists(destination.path)
      }
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      let staging = stagingURL(for: destination, operationID: operationID)
      try? FileManager.default.removeItem(at: staging)
      let before = try availableBytes(at: destination.deletingLastPathComponent())
      let started = DispatchTime.now().uptimeNanoseconds
      do {
        switch strategy {
        case .clone:
          guard clonefile(template.path, staging.path, 0) == 0 else {
            if errno == ENOTSUP || errno == EXDEV {
              throw F05DiskError.unsupportedClone(String(cString: strerror(errno)))
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          }
          try chmod(staging, mode: 0o600)
          _ = try F02Filesystem.assignUniqueIdentity(staging)
        case .sparseCopy:
          let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_DATA_SPARSE)
          guard copyfile(template.path, staging.path, nil, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          }
          try chmod(staging, mode: 0o600)
          _ = try F02Filesystem.assignUniqueIdentity(staging)
        case .format:
          try F02Filesystem.createBlank(
            at: staging,
            capacityBytes: capacityBytes,
            journaled: false
          )
          try chmod(staging, mode: 0o600)
        }
        try syncFile(staging)
        _ = try F02Filesystem.inspect(staging)
        try FileManager.default.moveItem(at: staging, to: destination)
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        return F05Preparation(
          strategy: strategy,
          capacityBytes: capacityBytes,
          elapsedNanoseconds: elapsed,
          availableBeforeBytes: before,
          availableAfterBytes: try availableBytes(at: destination.deletingLastPathComponent()),
          disk: try metrics(destination)
        )
      } catch {
        try? FileManager.default.removeItem(at: staging)
        throw map(error, operation: "prepare \(strategy.rawValue)")
      }
    }

    public static func metrics(_ url: URL) throws -> F05DiskMetrics {
      var info = stat()
      guard lstat(url.path, &info) == 0 else {
        throw F05DiskError.operation("lstat \(url.path): \(String(cString: strerror(errno)))")
      }
      let identity: F02FilesystemIdentity
      do {
        identity = try F02Filesystem.inspect(url)
      } catch {
        throw F05DiskError.invalidDisk("\(url.path): \(error)")
      }
      return F05DiskMetrics(
        path: url.path,
        logicalBytes: UInt64(info.st_size),
        allocatedBytes: UInt64(info.st_blocks) * 512,
        filesystemUUID: identity.uuid
      )
    }

    public static func availableBytes(at url: URL) throws -> UInt64 {
      var info = statfs()
      guard statfs(url.path, &info) == 0 else {
        throw F05DiskError.operation("statfs \(url.path): \(String(cString: strerror(errno)))")
      }
      return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    public static func filesystemName(at url: URL) throws -> String {
      var info = statfs()
      guard statfs(url.path, &info) == 0 else {
        throw F05DiskError.operation("statfs \(url.path): \(String(cString: strerror(errno)))")
      }
      return withUnsafePointer(to: &info.f_fstypename) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: Int(MFSNAMELEN)) {
          String(cString: $0)
        }
      }
    }

    public static func overwriteTail(_ url: URL, byteCount: Int, value: UInt8) throws {
      let handle = try FileHandle(forUpdating: url)
      defer { try? handle.close() }
      let size = try handle.seekToEnd()
      guard size >= UInt64(byteCount) else {
        throw F05DiskError.operation("disk smaller than COW overwrite")
      }
      try handle.seek(toOffset: size - UInt64(byteCount))
      let chunk = Data(repeating: value, count: min(byteCount, 1 << 20))
      var remaining = byteCount
      while remaining > 0 {
        let count = min(remaining, chunk.count)
        try handle.write(contentsOf: chunk.prefix(count))
        remaining -= count
      }
      try handle.synchronize()
    }

    public static func stagingURL(for destination: URL, operationID: String) -> URL {
      destination.deletingLastPathComponent().appendingPathComponent(
        ".\(destination.lastPathComponent).staging-\(operationID)"
      )
    }

    private static func chmod(_ url: URL, mode: mode_t) throws {
      guard Darwin.chmod(url.path, mode) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    private static func syncFile(_ url: URL) throws {
      let handle = try FileHandle(forUpdating: url)
      defer { try? handle.close() }
      try handle.synchronize()
    }

    private static func map(_ error: Error, operation: String) -> F05DiskError {
      if let known = error as? F05DiskError { return known }
      if let posix = error as? POSIXError, posix.code == .ENOSPC {
        return .hostSpaceExhausted("\(operation): host filesystem has no space")
      }
      let ns = error as NSError
      if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) {
        return .hostSpaceExhausted("\(operation): host filesystem has no space")
      }
      return .operation("\(operation): \(error)")
    }
  }
#endif
