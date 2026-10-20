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
    /// `SOCK_STREAM` as an `Int32` (Glibc imports it as an enum).
    #if canImport(Darwin)
    public static let streamSocket = SOCK_STREAM
    #else
    public static let streamSocket = Int32(SOCK_STREAM.rawValue)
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
