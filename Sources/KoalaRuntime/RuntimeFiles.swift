import KoalaSystem
import Foundation

enum RuntimeFiles {
    static func prepareRoot(_ root: URL) throws {
        try ensureDirectory(root, create: true)
    }

    static func prepareNewRun(_ layout: RuntimeLayout) throws {
        try prepareRoot(layout.root)
        guard mkdir(layout.directory.path, 0o700) == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("create run directory errno \(errno)")
        }
        try ensureDirectory(layout.directory, create: false)
    }

    /// S04A1: whether the runtime root is present and this run has no
    /// directory. Launch makes the run's directory before it spawns anything,
    /// and removes it only when it spawned nothing (`removeUnlaunched`). An
    /// unsafe root answers false.
    static func runNeverLaunched(_ layout: RuntimeLayout) -> Bool {
        guard (try? ensureDirectory(layout.root, create: false, repair: false)) != nil else { return false }
        var status = stat()
        return lstat(layout.directory.path, &status) != 0 && errno == ENOENT
    }

    /// Verifies, without modifying, the directories a worker runs in. The
    /// sandboxed worker may not change its manager's directories.
    static func ensureExistingRun(_ layout: RuntimeLayout) throws {
        try ensureDirectory(layout.root, create: false, repair: false)
        try ensureDirectory(layout.directory, create: false, repair: false)
    }

    static func writeNew(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("create \(url.lastPathComponent) errno \(errno)")
        }
        do {
            try validateRegular(descriptor, mode: mode)
            try writeAll(data, to: descriptor)
            guard fsync(descriptor) == 0 else {
                throw RuntimeProcessError.process("fsync \(url.lastPathComponent) errno \(errno)")
            }
            close(descriptor)
        } catch {
            close(descriptor)
            unlink(url.path)
            throw error
        }
    }

    static func replace<T: Encodable>(_ value: T, at url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0a)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
        try writeNew(data, to: temporary)
        guard rename(temporary.path, url.path) == 0 else {
            let saved = errno
            unlink(temporary.path)
            throw RuntimeProcessError.process("publish \(url.lastPathComponent) errno \(saved)")
        }
        try syncDirectory(url.deletingLastPathComponent())
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let descriptor = try openPrivate(url, flags: O_RDONLY)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 0,
              info.st_size <= limit else {
            throw RuntimeProcessError.unsafeRuntimePath("invalid \(url.lastPathComponent) size")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.read(upToCount: limit + 1) ?? Data()  // L10C: bounded
        guard data.count <= limit else {
            throw RuntimeProcessError.unsafeRuntimePath("growing \(url.lastPathComponent)")
        }
        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, from url: URL, limit: Int) throws -> T {
        try JSONDecoder().decode(type, from: read(url, limit: limit))
    }

    static func openPrivate(_ url: URL, flags: Int32) throws -> Int32 {
        // L10C: O_NONBLOCK, so a FIFO in the file's place is refused by the
        // check below instead of blocking the open; it changes nothing for
        // the regular file the check requires.
        let descriptor = open(url.path, flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("open \(url.lastPathComponent) errno \(errno)")
        }
        do { try validateRegular(descriptor, mode: 0o600); return descriptor }
        catch { close(descriptor); throw error }
    }

    static func createEmpty(_ url: URL) throws -> Int32 {
        let descriptor = open(
            url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("create \(url.lastPathComponent) errno \(errno)")
        }
        do { try validateRegular(descriptor, mode: 0o600); return descriptor }
        catch { close(descriptor); unlink(url.path); throw error }
    }

    static func regularFileExists(_ url: URL) throws -> Bool {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw RuntimeProcessError.unsafeRuntimePath(
                "inspect \(url.lastPathComponent) errno \(errno)")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath(
                "private regular \(url.lastPathComponent) required")
        }
        return true
    }

    static func duplicate(_ descriptor: Int32, minimum: Int32 = 20) throws -> Int32 {
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, minimum)
        guard copy >= 0 else {
            throw RuntimeProcessError.process("duplicate descriptor errno \(errno)")
        }
        return copy
    }

    static func validateRegular(_ descriptor: Int32, mode: mode_t) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0,
              fchmod(descriptor, mode) == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("private regular file required")
        }
    }

    static func canonicalEvidence(source: String, runID: String) -> Data {
        (try? JSONSerialization.data(
            withJSONObject: ["runId": runID, "source": source],
            options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{\"source\":\"runtime\"}".utf8)
    }

    private static func ensureDirectory(
        _ url: URL, create: Bool, repair: Bool = true
    ) throws {
        if create && mkdir(url.path, 0o700) != 0 && errno != EEXIST {
            throw RuntimeProcessError.unsafeRuntimePath("create directory errno \(errno)")
        }
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0,
              !repair || chmod(url.path, 0o700) == 0,
              url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else {
            throw RuntimeProcessError.unsafeRuntimePath("owned directory required")
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = LibC.write(
                    descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw RuntimeProcessError.process("write file errno \(errno)")
                }
                guard count > 0 else { throw RuntimeProcessError.process("short write") }
                offset += count
            }
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("open parent directory errno \(errno)")
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw RuntimeProcessError.process("sync parent directory errno \(errno)")
        }
    }
}
