import Foundation

/// C60 (#489): whether a VM, as `listVMs` reports it, keeps the manager from
/// stopping. `koala system stop` and `koala system install` use this one rule.
public enum VMLiveness {
    /// States with no worker running. A `Deleting` VM's run has ended (a
    /// removal starts only then), and its cleanup resumes when the manager
    /// next starts. A `Creating` VM is still preparing its image, so it counts
    /// as live: stopping would interrupt that.
    public static let workerless: Set<String> = ["Stopped", "Failed", "Deleting", "Deleted"]

    /// The VMs that keep the manager from stopping.
    public static func live(_ vms: [[String: Any]]) -> [[String: Any]] {
        vms.filter { !workerless.contains($0["observedState"] as? String ?? "") }
    }
}
