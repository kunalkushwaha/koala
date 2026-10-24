// L04B1 (ADR 0006): per-process confinement on Linux hosts. A program is
// started under no_new_privs, one Landlock domain and a seccomp allow-list
// (spawnConfined), checks its own confinement before reading any input
// (verifyConfined), and its parent can check it from /proc (confinementStatus).
// macOS confines Koala's processes with Seatbelt and the App Sandbox instead;
// none of this is compiled there.
#if os(Linux)
import CKoalaSystem
import Foundation

/// What a confined program may do: the paths it may use (Landlock), the TCP
/// ports it may connect to, the syscalls it may make (seccomp) and whether
/// setuid/setgid modes are refused. Everything else is refused. Abstract Unix
/// sockets and signals outside the program's domain are always refused.
public struct Confinement: Sendable {
    public enum Access: Sendable {
        /// Read files and list directories.
        case read
        /// `read`, and execute.
        case readExecute
        /// Read, write, create, remove, rename within, truncate.
        case readWrite
        /// Read, write and ioctl on a character device.
        case device
    }

    public var paths: [(path: String, access: Access)]
    /// `nil`: TCP is not handled by Landlock (seccomp still decides whether
    /// sockets exist). `[]`: every TCP bind and connect is refused.
    public var tcpConnectPorts: [UInt16]?
    /// Syscall names (this architecture's). Unknown names refuse the spawn.
    public var syscalls: [String]
    public var denySetuidModes: Bool
    /// Read access to /proc. Swift programs need it: the runtime reads its
    /// arguments from /proc/self, and libdispatch's thread-pool monitor reads
    /// /proc/<thread id>/stat for threads created after confinement (no rule
    /// on the process's own directory covers those) and crashes the process
    /// if it cannot. Landlock's ptrace scoping still refuses other processes'
    /// environ, maps, mem and fd entries; their cmdline, status and stat (what
    /// `ps` shows any user) stay readable (L04B2).
    public var procfsRead: Bool
    /// The Landlock ABI the kernel must offer; raised above 6 (ADR 0006 D3)
    /// only, never lowered.
    public var minimumLandlockABI: Int32
    /// L08F2: socket() and socketpair() only for AF_UNIX (EACCES otherwise).
    /// Landlock governs TCP alone; this closes UDP, ICMP and netlink.
    public var unixSocketsOnly: Bool
    /// L09F3: the program starts in its own user, PID and mount namespaces with
    /// a private /proc (and, with `.privateNoNetwork`, its own empty network
    /// namespace). Ask for it only where `Namespaces.available`: if the
    /// namespaces cannot be made, the program does not start.
    public var namespaces: NamespaceMode = .none
    /// L10A: no way to connect a Unix socket: socket(AF_UNIX) fails with
    /// EACCES and socketpair makes stream pairs only. For programs that use
    /// only the Unix sockets they are given (the broker, koala-net's session):
    /// Landlock does not mediate a connect to a socket's path.
    public var denyUnixConnect: Bool = false

    public init(paths: [(path: String, access: Access)], tcpConnectPorts: [UInt16]?, syscalls: [String],
                denySetuidModes: Bool = false, procfsRead: Bool = false, minimumLandlockABI: Int32 = 6,
                unixSocketsOnly: Bool = false) {
        self.paths = paths
        self.tcpConnectPorts = tcpConnectPorts
        self.syscalls = syscalls
        self.denySetuidModes = denySetuidModes
        self.procfsRead = procfsRead
        self.minimumLandlockABI = max(minimumLandlockABI, 6)
        self.unixSocketsOnly = unixSocketsOnly
    }

    var accessMask: (Access) -> UInt64 {
        { access in
            switch access {
            case .read: UInt64(KOALA_LANDLOCK_READ_FILE) | UInt64(KOALA_LANDLOCK_READ_DIR)
            case .readExecute: UInt64(KOALA_LANDLOCK_READ_FILE) | UInt64(KOALA_LANDLOCK_READ_DIR) | UInt64(KOALA_LANDLOCK_EXECUTE)
            case .readWrite:
                [KOALA_LANDLOCK_READ_FILE, KOALA_LANDLOCK_READ_DIR, KOALA_LANDLOCK_WRITE_FILE, KOALA_LANDLOCK_REMOVE_DIR,
                 KOALA_LANDLOCK_REMOVE_FILE, KOALA_LANDLOCK_MAKE_DIR, KOALA_LANDLOCK_MAKE_REG, KOALA_LANDLOCK_MAKE_SOCK,
                 KOALA_LANDLOCK_MAKE_FIFO, KOALA_LANDLOCK_MAKE_SYM, KOALA_LANDLOCK_REFER, KOALA_LANDLOCK_TRUNCATE]
                    .reduce(UInt64(0)) { $0 | UInt64($1) }
            case .device: UInt64(KOALA_LANDLOCK_READ_FILE) | UInt64(KOALA_LANDLOCK_WRITE_FILE) | UInt64(KOALA_LANDLOCK_IOCTL_DEV)
            }
        }
    }
}

/// Every syscall name this architecture's table knows (for learning an
/// allow-list under a permissive one; never a production profile).
public func allSyscallNames() -> [String] {
    var names: [String] = []
    while let name = koala_syscall_name(Int32(names.count)) { names.append(String(cString: name)) }
    return names
}

/// The directories of the shared libraries this process has mapped (from
/// /proc/self/maps): a program built and linked as this one is (Koala's
/// helpers are) needs read and execute on them to start.
public func mappedLibraryDirectories() -> [String] {
    guard let maps = try? String(contentsOfFile: "/proc/self/maps", encoding: .utf8) else { return [] }
    var directories = Set<String>()
    for line in maps.split(separator: "\n") {
        guard let path = line.split(separator: " ", omittingEmptySubsequences: true).dropFirst(5).first,
              path.hasPrefix("/"), path.contains(".so") else { continue }
        directories.insert((String(path) as NSString).deletingLastPathComponent)
    }
    return directories.sorted()
}

/// What any dynamically linked program built here needs to start: read and
/// execute on the libraries this process maps and on the standard library
/// directories that exist (a debug build links Swift runtime libraries the
/// caller may not have loaded), and read on the loader's cache (L04B2).
public func programLoadingPaths() -> [(path: String, access: Confinement.Access)] {
    let standard = ["/usr/lib/swift/linux", "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64"]
        .filter { FileManager.default.fileExists(atPath: $0) }
    let libraries = Set(mappedLibraryDirectories() + standard).sorted()
        .map { (path: $0, access: Confinement.Access.readExecute) }
    let cache: [(path: String, access: Confinement.Access)] =
        FileManager.default.fileExists(atPath: "/etc/ld.so.cache") ? [("/etc/ld.so.cache", .read)] : []
    return cache + libraries
}

/// L07E2: whether pidfd_getfd works here (koala-confine's connect supervision
/// needs it; a container's default seccomp profile refuses it).
public func pidfdGetfdAvailable() -> Bool { koala_pidfd_getfd_available() == 1 }

/// L07G1: SIGKILLs every process of this user (not this one) whose command
/// line names `needle`, and waits up to `timeout` for them to exit. Returns
/// the number killed; throws if one could not be signalled or did not exit.
public func reapProcesses(naming needle: String, timeoutMilliseconds timeout: Int32 = 5_000) throws -> Int {
    let result = koala_reap_matching(needle, geteuid(), timeout)
    guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -result) ?? .EIO) }
    return Int(result)
}

/// The kernel's Landlock ABI version (0: unavailable).
public func landlockABI() -> Int32 { koala_landlock_abi() }

/// `spawnMapped` with `confinement` applied in the child, after its
/// descriptors are in place and before `execve`. Returns 0 with `pid` set, or
/// an errno value with no child running: ENOSYS when the kernel's Landlock is
/// older than required or the architecture is not supported, EINVAL for an
/// unknown syscall name, the open error for a missing path.
public func spawnConfined(
    _ path: String, _ argv: [UnsafeMutablePointer<CChar>?], _ envp: [UnsafeMutablePointer<CChar>?],
    map: [(source: Int32, target: Int32)], confinement: Confinement, pid: inout pid_t
) -> Int32 {
    guard argv.last == .some(nil), envp.last == .some(nil) else { return EINVAL }
    var numbers: [Int32] = []
    for name in confinement.syscalls {
        let number = koala_syscall_number(name)
        guard number >= 0 else { return EINVAL }
        numbers.append(number)
    }
    // L10B: namespaces through the package's koala-confine, where it is the route.
    if confinement.namespaces != .none, let gateway = Namespaces.gateway {
        return spawnThroughGateway(gateway, path, argv, envp, map: map, confinement: confinement, pid: &pid)
    }
    var fds: [Int32] = []
    defer { fds.forEach { close($0) } }
    let paths = confinement.paths + (confinement.procfsRead ? [(path: "/proc", access: Confinement.Access.read)] : [])
    for rule in paths {
        let fd = koala_open_path(rule.path)
        guard fd >= 0 else { return errno }
        fds.append(fd)
    }
    let access = paths.map { confinement.accessMask($0.access) }
    let ports = confinement.tcpConnectPorts ?? []
    let sources = map.map(\.source), targets = map.map(\.target)
    return argv.withUnsafeBufferPointer { arguments in
        envp.withUnsafeBufferPointer { environment in
            sources.withUnsafeBufferPointer { from in
                targets.withUnsafeBufferPointer { to in
                    fds.withUnsafeBufferPointer { pathFDs in
                        access.withUnsafeBufferPointer { pathAccess in
                            ports.withUnsafeBufferPointer { portList in
                                numbers.withUnsafeBufferPointer { syscallList in
                                    var c = koala_confinement(
                                        path_fds: pathFDs.baseAddress, path_access: pathAccess.baseAddress,
                                        path_count: Int32(fds.count),
                                        handle_tcp: confinement.tcpConnectPorts == nil ? 0 : 1,
                                        connect_ports: portList.baseAddress, connect_port_count: Int32(ports.count),
                                        syscalls: syscallList.baseAddress, syscall_count: Int32(numbers.count),
                                        deny_setuid_modes: confinement.denySetuidModes ? 1 : 0,
                                        minimum_landlock_abi: confinement.minimumLandlockABI,
                                        unix_sockets_only: confinement.unixSocketsOnly ? 1 : 0,
                                        namespaces: confinement.namespaces.rawValue,
                                        proc_access: confinement.namespaces != .none && confinement.procfsRead
                                            ? confinement.accessMask(.read) : 0,
                                        deny_unix_connect: confinement.denyUnixConnect ? 1 : 0)
                                    return koala_spawn_confined(path, arguments.baseAddress, environment.baseAddress,
                                                                from.baseAddress, to.baseAddress, Int32(map.count), &c, &pid)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

extension Confinement {
    /// L10B: this confinement as a koala-confine profile (protocol 2), for
    /// `program`; nil if a path cannot be written on one line.
    public func koalaConfineProfile() -> String? {
        var lines = ["# koala-confine profile (spawnConfined, L10B)"]
        let rules = paths + (procfsRead ? [(path: "/proc", access: Access.read)] : [])
        for rule in rules {
            guard rule.path.hasPrefix("/"), !rule.path.contains("\n"), !rule.path.contains("\0") else { return nil }
            let kind: String
            switch rule.access {
            case .read: kind = "ro"
            case .readExecute: kind = "rx"
            case .readWrite: kind = "rw"
            case .device: kind = "dev"
            }
            lines.append("\(kind) \(rule.path)")
        }
        if let ports = tcpConnectPorts {
            lines += ports.map { "tcp-port \($0)" }
        } else {
            lines.append("tcp-unhandled")
        }
        if denySetuidModes { lines.append("deny-setuid-modes") }
        if unixSocketsOnly { lines.append("unix-sockets-only") }
        if denyUnixConnect { lines.append("deny-unix-connect") }
        if minimumLandlockABI > 6 { lines.append("landlock-abi \(minimumLandlockABI)") }
        switch namespaces {
        case .none: break
        case .privateProc: lines.append("namespaces")
        case .privateNoNetwork: lines.append("no-network")
        }
        lines += syscalls.map { "syscall \($0)" }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// L10B: `program` started by the package's koala-confine (`gateway`) with
/// `confinement` as its profile, on a pipe at the first descriptor above the
/// map (koala-confine reads it whole and closes it). koala-confine makes the
/// namespaces, confines the program and runs it as their PID 1; it stays
/// outside as its parent, forwards SIGTERM, SIGINT and SIGHUP, and exits as
/// the program does. `pid` is koala-confine's (isConfinedChild looks past it).
func spawnThroughGateway(
    _ gateway: String, _ program: String, _ argv: [UnsafeMutablePointer<CChar>?],
    _ envp: [UnsafeMutablePointer<CChar>?], map: [(source: Int32, target: Int32)],
    confinement: Confinement, pid: inout pid_t
) -> Int32 {
    guard let profile = confinement.koalaConfineProfile() else { return EINVAL }
    var channel: [Int32] = [-1, -1]
    guard pipe(&channel) == 0 else { return errno }
    _ = fcntl(channel[0], F_SETFD, FD_CLOEXEC); _ = fcntl(channel[1], F_SETFD, FD_CLOEXEC)
    defer { if channel[0] >= 0 { close(channel[0]) } }
    let bytes = Array(profile.utf8)
    // Written before the spawn: a pipe holds 64 KiB, and a profile is a few.
    let written = bytes.count <= 60_000 ? bytes.withUnsafeBytes { write(channel[1], $0.baseAddress, $0.count) } : -1
    close(channel[1])
    guard written == bytes.count else { return E2BIG }
    let descriptor = max(2, map.map(\.target).max() ?? 2) + 1
    var values = [gateway, "--profile-fd", String(descriptor), "--", program]
    for argument in argv.dropFirst() { if let argument { values.append(String(cString: argument)) } }
    var arguments = values.map { strdup($0) }
    arguments.append(nil)
    defer { arguments.forEach { free($0) } }
    return spawnMapped(gateway, arguments, envp, map: map + [(source: channel[0], target: descriptor)], pid: &pid)
}

/// L08D6: `spawnConfined`'s confinement applied to this process, which then
/// becomes `path` (`execve` in place: the same PID and every descriptor not
/// marked close-on-exec). no_new_privs, the Landlock domain, then the seccomp
/// filter, as for a spawned child. Returns only on failure, with an errno
/// value (EINVAL for an unknown syscall name or an unterminated argv/envp).
public func execConfined(
    _ path: String, _ argv: [UnsafeMutablePointer<CChar>?], _ envp: [UnsafeMutablePointer<CChar>?],
    confinement: Confinement
) -> Int32 {
    guard argv.last == .some(nil), envp.last == .some(nil) else { return EINVAL }
    var numbers: [Int32] = []
    for name in confinement.syscalls {
        let number = koala_syscall_number(name)
        guard number >= 0 else { return EINVAL }
        numbers.append(number)
    }
    var fds: [Int32] = []
    defer { fds.forEach { close($0) } }
    let paths = confinement.paths + (confinement.procfsRead ? [(path: "/proc", access: Confinement.Access.read)] : [])
    for rule in paths {
        let fd = koala_open_path(rule.path)
        guard fd >= 0 else { return errno }
        fds.append(fd)
    }
    let access = paths.map { confinement.accessMask($0.access) }
    let ports = confinement.tcpConnectPorts ?? []
    return argv.withUnsafeBufferPointer { arguments in
        envp.withUnsafeBufferPointer { environment in
            fds.withUnsafeBufferPointer { pathFDs in
                access.withUnsafeBufferPointer { pathAccess in
                    ports.withUnsafeBufferPointer { portList in
                        numbers.withUnsafeBufferPointer { syscallList in
                            var c = koala_confinement(
                                path_fds: pathFDs.baseAddress, path_access: pathAccess.baseAddress,
                                path_count: Int32(fds.count),
                                handle_tcp: confinement.tcpConnectPorts == nil ? 0 : 1,
                                connect_ports: portList.baseAddress, connect_port_count: Int32(ports.count),
                                syscalls: syscallList.baseAddress, syscall_count: Int32(numbers.count),
                                deny_setuid_modes: confinement.denySetuidModes ? 1 : 0,
                                minimum_landlock_abi: confinement.minimumLandlockABI,
                                        unix_sockets_only: confinement.unixSocketsOnly ? 1 : 0,
                                        namespaces: 0, proc_access: 0,
                                        deny_unix_connect: confinement.denyUnixConnect ? 1 : 0)
                            return koala_exec_supervised(path, arguments.baseAddress, environment.baseAddress,
                                                         &c, nil, nil, 0)
                        }
                    }
                }
            }
        }
    }
}

/// Why a program is not confined (`verifyConfined`).
public struct ConfinementError: Error, CustomStringConvertible {
    public let description: String
}

/// A confined program's own check, before it reads any input: no_new_privs
/// is set, **Koala's** seccomp filter is installed (the canary: a container's
/// or systemd's filter also gives seccomp mode 2, so the mode alone proves
/// nothing), and opening `probe` (a path its confinement does not grant, such
/// as the user's home directory) is refused with EACCES by Landlock. Throws
/// the first reason it is not confined.
public func verifyConfined(probe: String) throws {
    var noNewPrivs: Int32 = 0, seccomp: Int32 = 0
    guard koala_confinement_self(&noNewPrivs, &seccomp) == 0 else {
        throw ConfinementError(description: "cannot read this process's confinement: errno \(errno)")
    }
    guard noNewPrivs == 1 else { throw ConfinementError(description: "no_new_privs is not set") }
    guard seccomp == 2 else { throw ConfinementError(description: "no seccomp filter is installed (mode \(seccomp))") }
    guard koala_confinement_canary() == 1 else {
        throw ConfinementError(description: "Koala's seccomp filter is not installed (an outer filter is not enough)")
    }
    let fd = open(probe, O_RDONLY | O_CLOEXEC)
    let failure = errno
    if fd >= 0 { close(fd) }
    guard fd < 0, failure == EACCES else {
        throw ConfinementError(description: fd >= 0
            ? "Landlock does not refuse \(probe)"
            : "opening \(probe) failed with errno \(failure), not Landlock's EACCES")
    }
}

/// A process's confinement as /proc/PID/status shows it: no_new_privs, and
/// how many seccomp filters it holds; nil if it cannot be read (pid 0: the
/// caller itself).
public func confinementStatus(pid: pid_t) -> (noNewPrivs: Bool, seccompFilters: Int)? {
    let path = pid == 0 ? "/proc/self/status" : "/proc/\(pid)/status"
    guard let status = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    func field(_ name: String) -> String? {
        status.split(separator: "\n").first { $0.hasPrefix(name) }?
            .dropFirst(name.count).trimmingCharacters(in: .whitespaces)
    }
    guard let noNewPrivs = field("NoNewPrivs:"), let filters = field("Seccomp_filters:").flatMap({ Int($0) }) else {
        return nil
    }
    return (noNewPrivs == "1", filters)
}

/// The parent's check of a child it started with spawnConfined: the child has
/// no_new_privs and at least one seccomp filter more than the parent (an
/// outer sandbox's filters are the parent's too, so they do not count).
public func isConfinedChild(pid: pid_t) -> Bool {
    guard let child = confinementStatus(pid: pid), let parent = confinementStatus(pid: 0) else { return false }
    if child.noNewPrivs && child.seccompFilters > parent.seccompFilters { return true }
    // L10B: started through the package's koala-confine, the program is its
    // child (koala-confine stays outside, in a Landlock domain of its own).
    guard let gateway = Namespaces.gateway,
          (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) == gateway else { return false }
    let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task")) ?? []
    let children = tasks.flatMap { task in
        ((try? String(contentsOfFile: "/proc/\(pid)/task/\(task)/children", encoding: .utf8)) ?? "")
            .split(separator: " ").compactMap { pid_t($0) }
    }
    return !children.isEmpty && children.allSatisfy { program in
        guard let status = confinementStatus(pid: program) else { return false }
        return status.noNewPrivs && status.seccompFilters > parent.seccompFilters
    }
}
#endif
