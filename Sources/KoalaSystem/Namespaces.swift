// L09F: user, PID and mount namespaces for Koala's confined helpers, each with
// a private /proc. Ubuntu's AppArmor refuses user namespaces to programs
// without a profile that allows them; the koala .deb installs one for
// koala-manager and koala-confine (packaging/linux/apparmor/koala). Without
// it (an archive install that did not load it), helpers run as before,
// recorded as weaker (L08F4).
#if os(Linux)
import CKoalaSystem
import Foundation

public enum Namespaces {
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
