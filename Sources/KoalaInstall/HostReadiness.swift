import Foundation
import KoalaSystem
#if os(Linux)
import CKoalaSystem
#endif

/// L06F1: whether this host can run Koala, as checks a person can act on.
/// Each failure carries a one-line fix that names the command; Koala never
/// runs a privileged step itself (ADR 0006 D4). `koala system check` prints
/// them, and the installer refuses on the first failure (L06F2).
public struct ReadinessCheck: Equatable, Sendable {
    public enum Result: String, Sendable { case pass, fail, info }

    public let name: String
    public let result: Result
    public let detail: String
    /// For a failure: what to do, in one line.
    public let fix: String?

    public init(_ name: String, _ result: Result, _ detail: String, fix: String? = nil) {
        self.name = name; self.result = result; self.detail = detail; self.fix = fix
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["name": name, "result": result.rawValue, "detail": detail]
        if let fix { object["fix"] = fix }
        return object
    }
}

public enum HostReadiness {
    public static func ready(_ checks: [ReadinessCheck]) -> Bool { !checks.contains { $0.result == .fail } }

    #if os(Linux)
    /// Where the checks look; tests pass fixture trees.
    public struct Host: Sendable {
        public var proc = "/proc"
        public var sys = "/sys"
        public var kvm = "/dev/kvm"
        public var kernelRelease: String = Self.release()
        public var landlockABI: Int32 = KoalaSystem.landlockABI()
        public var effectiveUser: uid_t = geteuid()
        public var runtimeDirectory: String? = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"]
        /// The directory Koala's data goes in (or would): its file system decides the clone mode.
        public var dataDirectory: String = HostReadiness.defaultDataDirectory()
        /// 1 Secret Service present, 0 absent, -1 no session bus.
        public var secretService: @Sendable () -> Int32 = { koala_session_bus_has_name("org.freedesktop.secrets") }
        /// L09F: nil when helpers can get their own namespaces and a private
        /// /proc here; otherwise why not.
        public var namespaces: @Sendable () -> String? = { HostReadiness.probeNamespaces() }

        public init() {}

        static func release() -> String {
            var names = utsname()
            uname(&names)
            return withUnsafeBytes(of: names.release) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// `$XDG_DATA_HOME/koala`, else `~/.local/share/koala`.
    public static func defaultDataDirectory() -> String {
        if let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], data.hasPrefix("/") { return data + "/koala" }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/koala").path
    }

    public static let minimumKernel = (major: 6, minor: 12)
    /// The `secrets` check's detail when the session has a Secret Service;
    /// the installer then chooses that store (L06F2).
    public static let secretServiceDetail = "the session's Secret Service (keyring)"
    public static let minimumLandlockABI: Int32 = 6

    public static func checks(_ host: Host = Host()) -> [ReadinessCheck] {
        [user(host), kernel(host), landlock(host), kvm(host), cgroup(host), psi(host), session(host),
         storage(host), secrets(host), namespaces(host)]
    }

    static func user(_ host: Host) -> ReadinessCheck {
        host.effectiveUser == 0
            ? ReadinessCheck("user", .fail, "running as root", fix: "run koala as your own user, not root")
            : ReadinessCheck("user", .pass, "uid \(host.effectiveUser)")
    }

    static func kernel(_ host: Host) -> ReadinessCheck {
        let parts = host.kernelRelease.split(whereSeparator: { !$0.isNumber }).prefix(2).compactMap { Int($0) }
        guard parts.count == 2 else {
            return ReadinessCheck("kernel", .fail, "unreadable release \(host.kernelRelease)",
                                  fix: "use Linux 6.12 or later")
        }
        let (major, minor) = (parts[0], parts[1])
        guard (major, minor) >= minimumKernel else {
            return ReadinessCheck("kernel", .fail, "Linux \(major).\(minor) is older than 6.12",
                                  fix: "install a 6.12+ kernel (Ubuntu 24.04: sudo apt install linux-generic-hwe-24.04), then reboot")
        }
        return ReadinessCheck("kernel", .pass, "Linux \(host.kernelRelease)")
    }

    static func landlock(_ host: Host) -> ReadinessCheck {
        guard host.landlockABI >= minimumLandlockABI else {
            let now = host.landlockABI <= 0 ? "Landlock is off" : "Landlock ABI \(host.landlockABI) is older than 6"
            return ReadinessCheck("landlock", .fail, now,
                                  fix: "use a kernel with Landlock ABI 6+ enabled (Ubuntu's 6.12+ kernels have it)")
        }
        return ReadinessCheck("landlock", .pass, "ABI \(host.landlockABI)")
    }

    static func kvm(_ host: Host) -> ReadinessCheck {
        let descriptor = open(host.kvm, O_RDWR | O_CLOEXEC)
        if descriptor >= 0 { close(descriptor); return ReadinessCheck("kvm", .pass, "\(host.kvm) is read-write") }
        switch errno {
        case ENOENT:
            return ReadinessCheck("kvm", .fail, "\(host.kvm) is missing",
                                  fix: "enable virtualization in the firmware, then: sudo modprobe kvm_intel (or kvm_amd)")
        case EACCES, EPERM:
            return ReadinessCheck("kvm", .fail, "\(host.kvm) is not open to you",
                                  fix: "sudo usermod -aG kvm $USER, then log out and in")
        default:
            return ReadinessCheck("kvm", .fail, "\(host.kvm) cannot be opened (errno \(errno))",
                                  fix: "check that the kvm module is loaded: lsmod | grep kvm")
        }
    }

    static func cgroup(_ host: Host) -> ReadinessCheck {
        guard let rootControllers = read(host.sys + "/fs/cgroup/cgroup.controllers") else {
            return ReadinessCheck("cgroup", .fail, "cgroup v2 is not mounted",
                                  fix: "boot with the unified cgroup hierarchy (systemd.unified_cgroup_hierarchy=1)")
        }
        _ = rootControllers
        let line = (read(host.proc + "/self/cgroup") ?? "").split(separator: "\n").first { $0.hasPrefix("0::/") }
        let path = line.map { String($0.dropFirst(3)) } ?? "/"
        // The user's service manager: user.slice/user-UID.slice/user@UID.service.
        guard let range = path.range(of: #"/user@[0-9]+\.service"#, options: .regularExpression) else {
            return ReadinessCheck("cgroup", .fail, "not inside a systemd user session (\(path))",
                                  fix: "log in through a systemd session (desktop or ssh), not su or a container")
        }
        let service = String(path[..<range.upperBound])
        let controllers = Set((read(host.sys + "/fs/cgroup" + service + "/cgroup.controllers") ?? "")
            .split(whereSeparator: \.isWhitespace).map(String.init))
        let missing = ["cpu", "memory", "pids"].filter { !controllers.contains($0) }
        guard missing.isEmpty else {
            return ReadinessCheck("cgroup", .fail, "\(missing.joined(separator: ", ")) not delegated to your session",
                                  fix: "delegate them: sudo systemctl edit user@.service, add [Service] Delegate=cpu memory pids")
        }
        return ReadinessCheck("cgroup", .pass, "v2; cpu, memory and pids delegated")
    }

    static func psi(_ host: Host) -> ReadinessCheck {
        read(host.proc + "/pressure/memory").map { $0.hasPrefix("some ") } == true
            ? ReadinessCheck("psi", .pass, "memory pressure readable")
            : ReadinessCheck("psi", .fail, "no memory pressure (PSI)", fix: "boot with psi=1")
    }

    static func session(_ host: Host) -> ReadinessCheck {
        guard let runtime = host.runtimeDirectory, runtime.hasPrefix("/"),
              FileManager.default.fileExists(atPath: runtime + "/systemd/private") else {
            return ReadinessCheck("session", .fail, "no systemd user session",
                                  fix: "log in through a systemd session; to keep Koala running when logged out: loginctl enable-linger $USER")
        }
        return ReadinessCheck("session", .pass, "systemd user session at \(runtime)")
    }

    /// Info: whether launches clone (XFS, btrfs) or copy (ext4) in the data
    /// directory's file system, tried with two small files there.
    static func storage(_ host: Host) -> ReadinessCheck {
        var directory = URL(fileURLWithPath: host.dataDirectory)
        while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
            directory.deleteLastPathComponent()
        }
        let source = directory.appendingPathComponent(".koala-clone-check-\(UUID().uuidString)")
        let clone = directory.appendingPathComponent(source.lastPathComponent + "-clone")
        defer { unlink(source.path); unlink(clone.path) }
        guard FileManager.default.createFile(atPath: source.path, contents: Data(repeating: 0x6b, count: 4096),
                                             attributes: [.posixPermissions: 0o600]) else {
            return ReadinessCheck("storage", .info, "unknown: \(directory.path) is not writable")
        }
        return cloneFile(source.path, clone.path) == 0
            ? ReadinessCheck("storage", .info, "clone: launches share the runtime files (\(directory.path))")
            : ReadinessCheck("storage", .info, "copy: each launch copies the root, about 0.6 s and its size (\(directory.path))")
    }

    static func secrets(_ host: Host) -> ReadinessCheck {
        switch host.secretService() {
        case 1: return ReadinessCheck("secrets", .info, secretServiceDetail)
        case 0: return ReadinessCheck("secrets", .info, "encrypted files (no Secret Service in the session)")
        default: return ReadinessCheck("secrets", .info, "encrypted files (no session bus)")
        }
    }

    /// L09F: optional. Without them helpers run as before, seeing other
    /// processes' /proc entries (L08F4); the koala package's AppArmor profile
    /// allows them on Ubuntu.
    static func namespaces(_ host: Host) -> ReadinessCheck {
        guard let reason = host.namespaces() else {
            // (L09H) Available only: helpers start using them with L09F2.
            return ReadinessCheck("namespaces", .pass, "available; helpers do not use them yet")
        }
        return ReadinessCheck("namespaces", .info,
                              "unavailable (\(reason)); the koala package's AppArmor profile allows them")
    }

    /// The probe runs a koala-confine that Koala's AppArmor profile names
    /// (koala itself does not need user namespaces): the installed copies
    /// first, under the data directory's `versions/`, which the manager
    /// runs from (an archive's own copy is not under a profiled path), then
    /// the payload's (the package's is). Available if any one says so.
    static func probeNamespaces(dataDirectory: String = HostReadiness.defaultDataDirectory()) -> String? {
        var candidates: [URL] = []
        let versions = URL(fileURLWithPath: dataDirectory).appendingPathComponent("versions")
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? []).sorted() {
            candidates.append(versions.appendingPathComponent(name).appendingPathComponent("koala-confine"))
        }
        if let prefix = InstallPayload.prefix(ofExecutable: "/proc/self/exe") {
            candidates.append(prefix.appendingPathComponent("libexec/koala/koala-confine"))
        }
        var reason = "no koala-confine beside koala"
        for confine in candidates where FileManager.default.isExecutableFile(atPath: confine.path) {
            guard let refused = probeNamespaces(confine: confine) else { return nil }
            reason = refused
        }
        return reason
    }

    static func probeNamespaces(confine: URL) -> String? {
        let process = Process()
        process.executableURL = confine
        process.arguments = ["--probe-namespaces"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "koala-confine did not start" }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus == 0 { return nil }
        // "namespaces: unavailable (STEP: REASON)"
        if let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close {
            return String(text[text.index(after: open)..<close])
        }
        return "koala-confine refused them"
    }

    static func read(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    #else
    /// macOS: the installer's own preflight (R02), shared.
    public static func checks() -> [ReadinessCheck] {
        var checks: [ReadinessCheck] = [
            geteuid() == 0 ? ReadinessCheck("user", .fail, "running as root", fix: "run koala as your own user, not root")
                           : ReadinessCheck("user", .pass, "uid \(geteuid())"),
        ]
        #if arch(arm64)
        checks.append(ReadinessCheck("architecture", .pass, "Apple silicon"))
        #else
        checks.append(ReadinessCheck("architecture", .fail, "an Intel Mac", fix: "Koala needs an Apple silicon Mac"))
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let text = "macOS \(version.majorVersion).\(version.minorVersion)"
        checks.append(version.majorVersion >= 26
            ? ReadinessCheck("os", .pass, text)
            : ReadinessCheck("os", .fail, text, fix: "update to macOS 26 or later"))
        return checks
    }
    #endif
}
