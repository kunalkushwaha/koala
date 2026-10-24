// L09F: user, PID and mount namespaces for Koala's confined helpers, each with
// a private /proc. Ubuntu's AppArmor refuses user namespaces to programs
// without a profile that allows them; the koala .deb installs one for
// koala-manager and koala-confine (packaging/linux/apparmor/koala). Without
// it (an archive install that did not load it), helpers run as before,
// recorded as weaker (L08F4).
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
    /// Whether this process may give its helpers their own namespaces: probed
    /// once, at first use (the manager logs it at start).
    public static let available: Bool = probe() == nil

    /// nil when this process may start a child in its own user, PID and mount
    /// namespaces with a private /proc; otherwise why not, as "STEP: reason".
    public static func probe() -> String? {
        var step: Int32 = 0
        let failure = koala_namespaces_probe(&step)
        guard failure != 0 else { return nil }
        return "\(String(cString: koala_namespace_step_name(step))): \(String(cString: strerror(failure)))"
    }
}
#endif
