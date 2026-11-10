// L01A: one place for the host C library and the calls that differ between
// Darwin and Linux. Everything here forwards to a single host call; none of it
// falls back to a weaker operation.
#if canImport(Darwin)
@_exported import Darwin
#elseif canImport(Glibc)
@_exported import Glibc
#else
#error("KoalaSystem supports Darwin and Glibc hosts only")
#endif
import CKoalaSystem
import Foundation

/// The C library's file and socket calls, for code whose own methods shadow
/// the C names.
public enum LibC {
    /// `SOCK_STREAM`, `SOCK_DGRAM` and `SOCK_SEQPACKET` as `Int32` (Glibc
    /// imports them as an enum).
    #if canImport(Darwin)
    public static let streamSocket = SOCK_STREAM
    public static let datagramSocket = SOCK_DGRAM
    public static let sequencedPacketSocket = SOCK_SEQPACKET
    #else
    public static let streamSocket = Int32(SOCK_STREAM.rawValue)
    public static let datagramSocket = Int32(SOCK_DGRAM.rawValue)
    public static let sequencedPacketSocket = Int32(SOCK_SEQPACKET.rawValue)
    #endif

    public static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        hostOpen(path, flags)
    }

    public static func open(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
        hostOpen(path, flags, mode)
    }

    @discardableResult
    public static func close(_ descriptor: Int32) -> Int32 { hostClose(descriptor) }

    public static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        hostRead(descriptor, buffer, count)
    }

    public static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        hostWrite(descriptor, buffer, count)
    }

    public static func connect(
        _ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t
    ) -> Int32 {
        hostConnect(descriptor, address, length)
    }

    public static func exit(_ status: Int32) -> Never { hostExit(status) }

    public static func bind(
        _ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t
    ) -> Int32 {
        hostBind(descriptor, address, length)
    }

    public static func accept(
        _ descriptor: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?
    ) -> Int32 {
        hostAccept(descriptor, address, length)
    }

    public static func socket(_ domain: Int32, _ type: Int32, _ protocolNumber: Int32) -> Int32 {
        hostSocket(domain, type, protocolNumber)
    }

    public static func symlink(_ target: UnsafePointer<CChar>, _ path: UnsafePointer<CChar>) -> Int32 {
        hostSymlink(target, path)
    }
}

/// The peer's credentials on a connected Unix socket, as at connect time:
/// `getpeereid` on Darwin, `SO_PEERCRED` on Linux. Nil on any failure.
public func peerCredentials(_ descriptor: Int32) -> (uid: uid_t, gid: gid_t)? {
    var uid = uid_t(), gid = gid_t()
    guard koala_peer_credentials(descriptor, &uid, &gid) == 0 else { return nil }
    return (uid, gid)
}

/// The path an open descriptor currently refers to, or nil. On Linux a
/// deleted file reads with a " (deleted)" suffix, so it never equals a live
/// path.
public func descriptorPath(_ descriptor: Int32) -> String? {
    #if canImport(Darwin)
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
    return String(cString: buffer)
    #else
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let length = readlink("/proc/self/fd/\(descriptor)", &buffer, buffer.count - 1)
    guard length > 0, length < buffer.count - 1 else { return nil }
    buffer[length] = 0
    let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    return path.hasPrefix("/") ? path : nil
    #endif
}

/// Flushes a file to stable storage: `F_FULLFSYNC`, falling back to `fsync`,
/// on Darwin; `fsync` on Linux. Returns 0, or -1 with errno set.
public func fullSync(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    if fcntl(descriptor, F_FULLFSYNC) == 0 { return 0 }
    #endif
    return fsync(descriptor)
}

/// Atomically exchanges two existing paths (`RENAME_SWAP` on Darwin,
/// `RENAME_EXCHANGE` on Linux). Returns 0, or -1 with errno set.
public func exchangePaths(_ first: String, _ second: String) -> Int32 {
    koala_rename_exchange(first, second)
}

/// Whether a number from `JSONSerialization` is a JSON `true` or `false`.
/// Darwin keeps its CoreFoundation type check. On Linux, Foundation also
/// gives booleans their own class, so the class is compared; `is Bool` cannot
/// be used, because it also matches the numbers 0 and 1.
public func isBooleanNumber(_ number: NSNumber) -> Bool {
    #if canImport(Darwin)
    CFGetTypeID(number) == CFBooleanGetTypeID()
    #else
    type(of: number) == booleanNumberClass
    #endif
}

#if !canImport(Darwin)
private let booleanNumberClass = type(of: NSNumber(value: true))
#endif

/// Whether a number from `JSONSerialization` holds a floating-point value
/// (`1.0`, `1e3`): `CFNumberIsFloatType` on Darwin; on Linux, an Objective-C
/// type of `f` or `d`, which is how Foundation there stores them (L01B3).
public func isFloatNumber(_ number: NSNumber) -> Bool {
    #if canImport(Darwin)
    CFNumberIsFloatType(number)
    #else
    let type = String(cString: number.objCType)
    return type == "f" || type == "d"
    #endif
}

/// The alignment of control-message headers and data (`CMSG_ALIGN`): 4 on
/// Darwin, `sizeof(size_t)` on Linux (L01B3).
public let controlMessageAlignment: Int = {
    #if canImport(Darwin)
    4
    #else
    MemoryLayout<Int>.size
    #endif
}()

/// Writes to a socket without raising `SIGPIPE` if the peer is gone. Darwin
/// sockets carry `SO_NOSIGPIPE`, so this is `write`; Linux has no such
/// option, so this is `send` with `MSG_NOSIGNAL`, or `write` for a
/// descriptor that is not a socket (L01B3).
public func writeNoSignal(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    write(descriptor, buffer, count)
    #else
    let sent = send(descriptor, buffer, count, Int32(MSG_NOSIGNAL))
    if sent < 0 && errno == ENOTSOCK { return write(descriptor, buffer, count) }
    return sent
    #endif
}

#if !canImport(Darwin)
/// L01C2: fills `buffer` from the kernel's CSPRNG (`getrandom(2)`), the
/// Linux counterpart of Darwin's `SecRandomCopyBytes`. False on failure.
public func secureRandom(_ buffer: UnsafeMutableRawBufferPointer) -> Bool {
    guard let base = buffer.baseAddress else { return buffer.isEmpty }
    var filled = 0
    while filled < buffer.count {
        let count = koala_getrandom(base + filled, UInt(buffer.count - filled))
        if count < 0 {
            if errno == EINTR { continue }
            return false
        }
        filled += Int(count)
    }
    return true
}
#endif

/// L01C4: every Koala executable calls this first. On Linux it ignores
/// `SIGPIPE` process-wide, so a write to a departed peer fails with `EPIPE`
/// (sockets have no `SO_NOSIGPIPE` there, and `FileHandle` and pipe writes
/// take no per-call flag). On Darwin it does nothing: sockets carry
/// `SO_NOSIGPIPE` and pipes `F_SETNOSIGPIPE`, as before.
public func ignoreSigPipe() {
    #if !canImport(Darwin)
    signal(SIGPIPE, SIG_IGN)
    #endif
}

/// L08A: runs `handler` on `queue` for each `signalNumber`, whose default
/// action is turned off. On Darwin, a dispatch signal source (kqueue sees the
/// signal whatever the masks). On Linux, libdispatch reads signals through
/// `signalfd`, which sees a signal only while no thread takes it: in a program
/// started from a shell some thread does, and the source fired only once that
/// thread woke (a `koala exec` ignored Ctrl-C until its command ended). So a
/// handler writes each signal to a pipe that a read source drains, for any
/// thread that takes it; and the dispatch source stays, for a process in
/// which every thread blocks it (a worker started from a Swift thread). Each
/// signal reaches one of the two. Keep the returned source; cancelling it
/// stops both.
public func installSignalSource(
    _ signalNumber: Int32, queue: DispatchQueue = .global(),
    handler: @escaping @Sendable () -> Void
) -> DispatchSourceSignal {
    #if canImport(Darwin)
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
    source.setEventHandler(handler: handler)
    source.activate()
    return source
    #else
    // The dispatch source first: activating it installs libdispatch's own
    // handler, which the pipe's handler below then replaces.
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
    source.setEventHandler(handler: handler)
    source.activate()
    var ends: [Int32] = [-1, -1]
    let piped = pipe(&ends) == 0 && ends.allSatisfy {
        fcntl($0, F_SETFD, FD_CLOEXEC) == 0 && fcntl($0, F_SETFL, fcntl($0, F_GETFL) | O_NONBLOCK) == 0
    }
    guard piped, koala_signal_to_pipe(signalNumber, ends[1]) == 0 else {
        signal(signalNumber, SIG_IGN)  // the dispatch source alone, as before
        return source
    }
    let readEnd = ends[0], writeEnd = ends[1]
    let reader = DispatchSource.makeReadSource(fileDescriptor: readEnd, queue: queue)
    reader.setCancelHandler { close(readEnd) }
    reader.setEventHandler {
        var bytes = [UInt8](repeating: 0, count: 64)
        while true {
            let count = bytes.withUnsafeMutableBytes { read(readEnd, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            for _ in 0..<count { handler() }
        }
    }
    reader.activate()
    source.setCancelHandler {
        signal(signalNumber, SIG_IGN)
        _ = koala_signal_to_pipe(signalNumber, -1)
        close(writeEnd)
        reader.cancel()
    }
    return source
    #endif
}

/// L01C4: flushes standard output: `fflush(stdout)` on Darwin; on Linux
/// `fflush(nil)` (every output stream), because Glibc's `stdout` is a
/// mutable global that Swift 6's concurrency checking refuses.
public func flushStandardOutput() {
    #if canImport(Darwin)
    fflush(stdout)
    #else
    fflush(nil)
    #endif
}

/// Keeps writes to a socket whose peer is gone from raising `SIGPIPE`.
/// Darwin: sets `SO_NOSIGPIPE`. Linux has no per-socket option: writes made
/// with `writeNoSignal` or `sendNoSignalFlags` are covered, and every Koala
/// executable ignores `SIGPIPE` process-wide on Linux (L01C4), which covers
/// `FileHandle` writes too. Returns 0, or -1 with errno set (L01C1).
public func setNoSigPipe(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
    var one: Int32 = 1
    return setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #else
    return 0
    #endif
}

/// The flags for `sendmsg` that keep a gone peer from raising `SIGPIPE`:
/// none on Darwin (sockets carry `SO_NOSIGPIPE`), `MSG_NOSIGNAL` on Linux.
public let sendNoSignalFlags: Int32 = {
    #if canImport(Darwin)
    0
    #else
    Int32(MSG_NOSIGNAL)
    #endif
}()

/// Sets the length field Darwin's `sockaddr_un` has and Linux's lacks.
public func setSocketAddressLength(_ address: inout sockaddr_un) {
    #if canImport(Darwin)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    #endif
}

/// What tells a replaced file from the original when device, inode and size
/// match. Linux reuses a freed inode number at once, so a file deleted and
/// recreated keeps them; its inode change time (which no caller can set)
/// differs. Darwin's file systems do not reuse inode numbers that way, so
/// there it is nil and identities stay as recorded before Linux support.
public func replacementStamp(_ status: stat) -> Int64? {
    #if canImport(Darwin)
    nil
    #else
    Int64(status.st_ctim.tv_sec) * 1_000_000_000 + Int64(status.st_ctim.tv_nsec)
    #endif
}

/// Renames a path, failing with `EEXIST` if the destination exists
/// (`RENAME_EXCL` on Darwin, `RENAME_NOREPLACE` on Linux). Returns 0, or -1
/// with errno set.
public func renameNoReplace(_ source: String, _ destination: String) -> Int32 {
    koala_rename_no_replace(source, destination)
}

/// Creates `destination` as a copy-on-write clone of `source`: `clonefile` on
/// Darwin, `FICLONE` on Linux (destination created exclusively, mode 0600).
/// A file system that cannot clone fails with `ENOTSUP` or `EXDEV` and leaves
/// no destination. Returns 0, or -1 with errno set (L01B1).
public func cloneFile(_ source: String, _ destination: String) -> Int32 {
    #if canImport(Darwin)
    clonefile(source, destination, 0)
    #else
    let input = open(source, O_RDONLY | O_CLOEXEC)
    guard input >= 0 else { return -1 }
    let result = inDirectory(of: destination) { koala_clone_at(input, $0, $1) }
    return closeKeepingErrno(input, result)
    #endif
}

/// Creates `name` in the open `directory` as a clone of the open `source`
/// (`fclonefileat` on Darwin). Same results as `cloneFile(_:_:)`.
public func cloneFile(_ source: Int32, intoDirectory directory: Int32, named name: String) -> Int32 {
    #if canImport(Darwin)
    fclonefileat(source, directory, name, 0)
    #else
    koala_clone_at(source, directory, name)
    #endif
}

/// How `cloneOrSparseCopy` made its copy.
public enum CopyMode: String, Sendable { case clone, sparseCopy }

/// L06A: a clone of `source` at `destination` (which must not exist). On
/// Linux, where the file system cannot clone (ENOTSUP or EXDEV: ext4, or
/// another file system), a sparse copy instead, holes kept (the user's
/// decision, 2026-10-21). On macOS a clone only, as before: Koala's data
/// directory is APFS. Returns 0 and the mode used, or -1 with errno set.
public func cloneOrSparseCopy(_ source: String, _ destination: String) -> (result: Int32, mode: CopyMode) {
    if cloneFile(source, destination) == 0 { return (0, .clone) }
    #if canImport(Darwin)
    return (-1, .clone)
    #else
    guard errno == ENOTSUP || errno == EXDEV else { return (-1, .clone) }
    return (sparseCopy(source, destination), .sparseCopy)
    #endif
}

/// Copies `source` to `destination`, keeping holes: `copyfile` with
/// `COPYFILE_ALL | COPYFILE_DATA_SPARSE` on Darwin. On Linux the destination
/// is created exclusively with mode 0600 and removed again on any failure.
/// Returns 0, or -1 with errno set (L01B1).
public func sparseCopy(_ source: String, _ destination: String) -> Int32 {
    #if canImport(Darwin)
    copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_DATA_SPARSE))
    #else
    let input = open(source, O_RDONLY | O_CLOEXEC)
    guard input >= 0 else { return -1 }
    let output = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard output >= 0 else { return closeKeepingErrno(input, -1) }
    let result = closeKeepingErrno(output, koala_sparse_copy(input, output))
    if result != 0 {
        let failure = errno
        unlink(destination)
        errno = failure
    }
    return closeKeepingErrno(input, result)
    #endif
}

/// Copies the open `input` into the open, empty `output`, keeping holes
/// (`fcopyfile` on Darwin). Returns 0, or -1 with errno set; the caller owns
/// and removes `output` (L01B1).
public func sparseCopy(_ input: Int32, _ output: Int32) -> Int32 {
    #if canImport(Darwin)
    fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_DATA_SPARSE))
    #else
    koala_sparse_copy(input, output)
    #endif
}

#if os(Linux)
/// L10E: releases the blocks of the first `length` bytes of `descriptor`
/// (a hole punched; the size is kept). Returns 0, or -1 with errno set.
public func punchHole(_ descriptor: Int32, length: Int64) -> Int32 {
    koala_punch_hole(descriptor, length)
}
#endif

/// C15: releases the blocks of `length` bytes of `descriptor` from `offset`
/// (a hole punched; the size is kept; reading it gives zeros):
/// `fallocate(PUNCH_HOLE)` on Linux, `F_PUNCHHOLE` on Darwin. Both ends
/// must be multiples of the file system's block size on Darwin. Returns 0,
/// or -1 with errno set.
public func punchHole(_ descriptor: Int32, offset: Int64, length: Int64) -> Int32 {
    #if canImport(Darwin)
    var range = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(offset), fp_length: off_t(length))
    return fcntl(descriptor, F_PUNCHHOLE, &range) == -1 ? -1 : 0
    #else
    koala_punch_range(descriptor, offset, length)
    #endif
}

/// C43: the offset of the first byte of `descriptor` that isn't in a hole
/// (`lseek(SEEK_DATA)`), or nil when there is none (an empty file, or only a
/// hole). A file system that can't tell answers 0, which is always safe: the
/// caller then reads from the start. Moves the file offset.
public func firstData(_ descriptor: Int32) -> Int64? {
    #if canImport(Darwin)
    let offset = Int64(lseek(descriptor, 0, SEEK_DATA))
    #else
    let offset = koala_seek_data(descriptor, 0)
    #endif
    if offset >= 0 { return offset }
    return errno == ENXIO ? nil : 0
}

/// The birth time of the open file `descriptor`, whose `fstat` is `status`:
/// `st_birthtimespec` on Darwin, `statx` on Linux. Nil when the file system
/// does not record one, or on error (L01B1).
public func birthTime(_ descriptor: Int32, _ status: stat) -> (seconds: Int, nanoseconds: Int)? {
    #if canImport(Darwin)
    (Int(status.st_birthtimespec.tv_sec), Int(status.st_birthtimespec.tv_nsec))
    #else
    var seconds: Int64 = 0
    var nanoseconds = 0
    guard koala_birth_time(descriptor, &seconds, &nanoseconds) == 0 else { return nil }
    return (Int(seconds), nanoseconds)
    #endif
}

/// A file's modification time (L01B1).
public func modificationTime(_ status: stat) -> (seconds: Int, nanoseconds: Int) {
    #if canImport(Darwin)
    (Int(status.st_mtimespec.tv_sec), Int(status.st_mtimespec.tv_nsec))
    #else
    (Int(status.st_mtim.tv_sec), Int(status.st_mtim.tv_nsec))
    #endif
}

#if !canImport(Darwin)
/// L01B2: starts `path` with exactly 1 (`stdout`), 2 (`stderr`) and
/// `inherit` open, as Darwin's `posix_spawn` does with
/// `POSIX_SPAWN_CLOEXEC_DEFAULT` and `addinherit_np`: every other descriptor,
/// 0 included, is closed in the child (`close_range`) whatever its flags.
/// `argv` and `envp` are nil-terminated. Returns 0 with `pid` set, or an
/// errno value; `EINVAL` for a listed descriptor below 3 or a duplicate.
public func spawnInheritingOnly(
    _ path: String, _ argv: [UnsafeMutablePointer<CChar>?], _ envp: [UnsafeMutablePointer<CChar>?],
    inherit: [Int32], stdout: Int32, stderr: Int32, pid: inout pid_t
) -> Int32 {
    guard argv.last == .some(nil), envp.last == .some(nil) else { return EINVAL }
    return argv.withUnsafeBufferPointer { arguments in
        envp.withUnsafeBufferPointer { environment in
            inherit.withUnsafeBufferPointer { descriptors in
                koala_spawn(path, arguments.baseAddress, environment.baseAddress,
                            descriptors.baseAddress, Int32(descriptors.count), stdout, stderr, &pid)
            }
        }
    }
}

/// L01B4: starts `path` with exactly the mapped descriptors open: each
/// `(source, target)` pair puts a copy of `source` at `target`, as Darwin's
/// `posix_spawn` does with `adddup2` and `POSIX_SPAWN_CLOEXEC_DEFAULT`; every
/// other descriptor is closed in the child. Targets are distinct and
/// non-negative, at most `spawnMappingLimit` pairs.
/// `argv` and `envp` are nil-terminated. Returns 0 with `pid` set, or an
/// errno value.
public func spawnMapped(
    _ path: String, _ argv: [UnsafeMutablePointer<CChar>?], _ envp: [UnsafeMutablePointer<CChar>?],
    map: [(source: Int32, target: Int32)], pid: inout pid_t
) -> Int32 {
    guard argv.last == .some(nil), envp.last == .some(nil) else { return EINVAL }
    let sources = map.map(\.source), targets = map.map(\.target)
    return argv.withUnsafeBufferPointer { arguments in
        envp.withUnsafeBufferPointer { environment in
            sources.withUnsafeBufferPointer { from in
                targets.withUnsafeBufferPointer { to in
                    koala_spawn_mapped(path, arguments.baseAddress, environment.baseAddress,
                                       from.baseAddress, to.baseAddress, Int32(map.count), &pid)
                }
            }
        }
    }
}

/// L08D2: the most `(source, target)` pairs one spawn takes (an image of
/// 96 layers gives its extractor 197).
public let spawnMappingLimit = Int(KOALA_SPAWN_MAX_MAPPINGS)

/// Closes `descriptor` and returns `result`, leaving errno as it was, since
/// callers decide on a fallback from errno.
private func closeKeepingErrno(_ descriptor: Int32, _ result: Int32) -> Int32 {
    let saved = errno
    close(descriptor)
    errno = saved
    return result
}

/// Runs `body` with the open parent directory of `path` and its last
/// component; -1 with errno set if the directory cannot be opened.
private func inDirectory(of path: String, _ body: (Int32, String) -> Int32) -> Int32 {
    let url = URL(fileURLWithPath: path)
    let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { return -1 }
    let result = body(directory, url.lastPathComponent)
    let failure = errno
    close(directory)
    errno = failure
    return result
}
#endif

/// Overwrites `count` bytes at `buffer` with zeros in a way the compiler
/// cannot remove: `memset_s` on Darwin, `explicit_bzero` on Linux (L01B1).
/// L06D3a: a directory descriptor only for `*at` calls. On Linux it is
/// `O_PATH`, which Landlock does not check, so a confined process can reach
/// a granted directory through an ungranted parent. Darwin opens it
/// read-only.
public func openDirectoryForLookup(_ path: String) -> Int32 {
    #if canImport(Darwin)
    open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    #else
    koala_open_path(path)
    #endif
}

public func secureZero(_ buffer: UnsafeMutableRawPointer, _ count: Int) {
    #if canImport(Darwin)
    _ = memset_s(buffer, count, 0, count)
    #else
    koala_secure_zero(buffer, count)
    #endif
}

/// The user's private directory for runtime files such as sockets:
/// `confstr(_CS_DARWIN_USER_TEMP_DIR)` on Darwin, `$XDG_RUNTIME_DIR` on Linux
/// (docs/linux-host.md). Nil when the host provides none (L01B1).
public func userRuntimeDirectory() -> String? {
    #if canImport(Darwin)
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    return length > 0 && length <= buffer.count ? String(cString: buffer) : nil
    #else
    if let value = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], value.hasPrefix("/") { return value }
    // L10G: without the variable (a shell outside a login session), the
    // user's systemd runtime directory when it exists and is theirs alone,
    // rather than the shared /tmp, where another user could take the name.
    let candidate = "/run/user/\(getuid())"
    var info = stat()
    guard lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
          info.st_mode & 0o077 == 0 else { return nil }
    return candidate
    #endif
}

/// Whole seconds of a file's modification time.
public func modificationSeconds(_ status: stat) -> Int {
    #if canImport(Darwin)
    Int(status.st_mtimespec.tv_sec)
    #else
    Int(status.st_mtim.tv_sec)
    #endif
}

/// A device number as Koala records it. Darwin keeps the value recorded
/// before Linux support (the 32-bit pattern); Linux keeps all 64 bits.
public func deviceNumber(_ device: dev_t) -> UInt64 {
    #if canImport(Darwin)
    UInt64(UInt32(bitPattern: device))
    #else
    UInt64(device)
    #endif
}

// File-scope forwarders: inside `LibC` the C names resolve to its own members.
private func hostOpen(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 { open(path, flags) }
private func hostOpen(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
    open(path, flags, mode)
}
private func hostClose(_ descriptor: Int32) -> Int32 { close(descriptor) }
private func hostRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}
private func hostWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    write(descriptor, buffer, count)
}
private func hostConnect(
    _ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t
) -> Int32 {
    connect(descriptor, address, length)
}
private func hostExit(_ status: Int32) -> Never { _exit(status) }
private func hostBind(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32 {
    bind(descriptor, address, length)
}
private func hostAccept(
    _ descriptor: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?
) -> Int32 {
    accept(descriptor, address, length)
}
private func hostSocket(_ domain: Int32, _ type: Int32, _ protocolNumber: Int32) -> Int32 {
    socket(domain, type, protocolNumber)
}
private func hostSymlink(_ target: UnsafePointer<CChar>, _ path: UnsafePointer<CChar>) -> Int32 {
    symlink(target, path)
}

/// L06G1 (ADR 0006, R26 as amended): guests are native to the host, with no
/// emulation. Apple silicon and ARM64 Linux run `linux/arm64` guests; x86_64
/// Linux runs `linux/amd64`. A spec, image, runtime bundle or catalog entry
/// for any other platform is refused.
public enum HostPlatform {
    #if arch(arm64)
    /// The OCI `architecture` of a guest on this host.
    public static let guestArchitecture = "arm64"
    /// OCI variants accepted for that architecture (nil: none given).
    public static let guestVariants: [String?] = [nil, "v8"]
    /// The host's own architecture, as `uname -m` would name it.
    public static let hostArchitecture = "arm64"
    #elseif arch(x86_64)
    public static let guestArchitecture = "amd64"
    public static let guestVariants: [String?] = [nil]
    public static let hostArchitecture = "x86_64"
    #else
    #error("Koala supports arm64 and x86_64 hosts only")
    #endif

    /// The spec, image and bundle platform: `linux/arm64` or `linux/amd64`.
    public static let guest = "linux/" + guestArchitecture

    /// L05B: the runtime contract this host's VM backend and worker keep, by
    /// OS rather than architecture (an arm64 Linux host is not a Mac): the
    /// device profile (1: Virtualization.framework, 2: Cloud Hypervisor) and
    /// how each run's worker is confined (ADR 0006 decision 4).
    #if canImport(Darwin)
    public static let deviceProfileMajor: Int64 = 1
    public static let workerMechanism = "seatbelt-per-run"
    #else
    public static let deviceProfileMajor: Int64 = 2
    public static let workerMechanism = "landlock-seccomp-per-run"
    #endif
    /// Every platform, device profile and mechanism a manifest may name; a
    /// known value for another host is incompatible, anything else corrupt.
    public static let knownGuests: Set<String> = ["linux/arm64", "linux/amd64"]
    public static let knownDeviceProfiles: Set<Int64> = [1, 2]
    public static let knownWorkerMechanisms: Set<String> = ["seatbelt-per-run", "landlock-seccomp-per-run"]
}

/// L07B: the guest agent every runtime bundle carries: `vminitd` and
/// `vmexec` from apple/containerization 0.47.0, on both hosts (Apple's vminit
/// image on the Mac; built from the same source on Linux, L05C). The host
/// library may come from another revision (Package.resolved: the fork with
/// L02B1's fixes); this names the guest side, which bundles record as
/// `upstreamAdapter.commit`.
public enum GuestAdapter {
    public static let commit = "bc994b88df46207fad7775b0eabc51947e315881"
}
