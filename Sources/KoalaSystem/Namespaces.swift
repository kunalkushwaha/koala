// L09F: user, PID and mount namespaces for Koala's confined helpers, each with
// a private /proc. Ubuntu's AppArmor refuses user namespaces to programs
// without a profile that allows them. Without namespaces (an archive install
// on such a host), helpers run as before, recorded as weaker (L08F4).
//
// L10B: the koala .deb's profile names only the package's own koala-confine,
// root-owned under /usr/lib/koala. (It named a path under each user's home
// before, which any local user could write, so it lifted Ubuntu's restriction
// for every program put there.) Where that koala-confine is in place, the
// manager starts its helpers through it (the gateway); otherwise it makes the
// namespaces itself where the host allows that (no restriction), or not at all.
#if os(Linux)
import CKoalaSystem
import Foundation

/// L09F3: `Confinement.namespaces`.
public enum NamespaceMode: Int32, Sendable {
    case none = 0
    /// Its own user, PID and mount namespaces, with a private /proc.
    case privateProc = 1
    /// Those, and its own network namespace: no network at all.
    case privateNoNetwork = 2
}

public enum Namespaces {
    /// L10B: how this process gives its helpers their namespaces.
    public enum Route: Sendable, Equatable {
        /// Through the package's koala-confine at this path.
        case gateway(String)
        /// It makes them itself: the host does not restrict them.
        case inProcess
        /// Not at all, and why.
        case unavailable(String)
    }

    /// L10B: where the koala .deb installs koala-confine, the only program its
    /// AppArmor profile lets make user namespaces.
    public static let packageConfine = "/usr/lib/koala/libexec/koala/koala-confine"

    /// Decided once, at first use (the manager logs it at start).
    public static let route: Route = decide()

    /// Whether this process may give its helpers their own namespaces.
    public static var available: Bool {
        if case .unavailable = route { return false }
        return true
    }

    /// The package's koala-confine, when helpers start through it.
    public static var gateway: String? {
        if case .gateway(let path) = route { return path }
        return nil
    }

    /// nil when helpers get their own namespaces; otherwise why not.
    public static func probe() -> String? {
        if case .unavailable(let reason) = route { return reason }
        return nil
    }

    /// The package's koala-confine when it is usable (`gatewayRefusal`), else
    /// this process's own namespaces when the host allows them, else neither.
    public static func decide(gateway path: String = packageConfine) -> Route {
        let refusal = gatewayRefusal(path)
        guard let refusal else { return .gateway(path) }
        var step: Int32 = 0
        let failure = koala_namespaces_probe(&step)
        if failure == 0 { return .inProcess }
        let here = "\(String(cString: koala_namespace_step_name(step))): \(String(cString: strerror(failure)))"
        return .unavailable(refusal == "not installed" ? here : "\(here); \(path): \(refusal)")
    }

    /// Why the koala-confine at `path` cannot be the gateway, or nil. It must
    /// be a regular file, it and every directory above it owned by root and
    /// writable by no one else, speak this build's profile language
    /// (`--protocol`), and be allowed its namespaces (`--probe-namespaces`).
    public static func gatewayRefusal(_ path: String) -> String? {
        var info = stat()
        guard path.hasPrefix("/"), lstat(path, &info) == 0 else { return "not installed" }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return "not a regular file" }
        var current = path
        while true {
            guard lstat(current, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  (info.st_mode & S_IFMT) != S_IFLNK else {
                return "\(current) is not owned by root, or others can write it"
            }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
            if current.isEmpty { current = "/" }
        }
        guard let reply = run(path, ["--protocol"]), reply.status == 0,
              reply.output.trimmingCharacters(in: .whitespacesAndNewlines) == String(KOALA_CONFINE_PROTOCOL) else {
            return "another version of Koala (run koala system install after upgrading the package)"
        }
        guard let probed = run(path, ["--probe-namespaces"]) else { return "did not start" }
        guard probed.status == 0 else {
            // "namespaces: unavailable (STEP: REASON)"
            let text = probed.output
            if let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close {
                return String(text[text.index(after: open)..<close])
            }
            return "namespaces refused"
        }
        return nil
    }

    private static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data.prefix(4096), as: UTF8.self))
    }
}
#endif
