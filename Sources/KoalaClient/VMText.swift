import Foundation

/// C32: refusals about one VM: what happened, then the command to use
/// instead, each within 100 columns.
public enum VMText {
    /// `koala stop` or `koala rm` of a running job's VM, which its job owns.
    public static func jobOwned(vm: String, execution: String?) -> [String] {
        let fix = execution.map { "koala execution cancel \(TerminalText.escape($0)) --wait" }
            ?? "koala execution cancel ID --wait (the ID is in koala inspect)"
        return CLIHelp.wrapLine("koala: \(TerminalText.escape(vm)) is a job's VM, which stops when its command ends; "
                                + "nothing was changed.", indent: 2)
            + CLIHelp.wrapLine("  To end it now: " + fix, indent: 4)
    }

    /// C62 (#496): `koala rm` of a VM the manager won't remove (only `Stopped`
    /// and `Failed` are removable); nil when it would, or when the state is one
    /// this CLI doesn't know, which leaves the decision to the manager.
    public static func notRemovable(vm: String, state: String) -> [String]? {
        let name = TerminalText.escape(vm)
        let stopFirst = "  Stop it first: koala stop \(name) --wait, then koala rm \(name)"
        let (what, fix): (String, String)
        switch state {
        case "Running", "Degraded":
            (what, fix) = ("\(name) is \(state.lowercased())", stopFirst)
        case "Starting":  // the manager doesn't stop a VM until it has started
            (what, fix) = ("\(name) is starting",
                           "  When koala list shows it Running: koala stop \(name) --wait, then koala rm \(name)")
        case "Stopping":
            (what, fix) = ("\(name) is stopping",
                           "  When koala list shows it Stopped: koala rm \(name)")
        case "TerminationUnknown":
            (what, fix) = ("\(name)'s end is unknown", stopFirst)
        case "Deleting":
            (what, fix) = ("\(name) is already being removed", "  See it go: koala list")
        default:
            return nil
        }
        return CLIHelp.wrapLine("koala: \(what); nothing was changed.", indent: 2)
            + CLIHelp.wrapLine(fix, indent: 4)
    }

    /// #501: `koala stop` of a VM the manager won't stop now: it stops only
    /// `Running`, `Degraded` and `TerminationUnknown` VMs, and a `Stopped` or
    /// `Failed` one succeeds without effect. Nil for those, and for a state
    /// this CLI doesn't know, which leaves the answer to the manager.
    /// `Stopping` without `--wait` (with it, the stop under way is waited for).
    public static func notStoppable(vm: String, state: String) -> [String]? {
        let name = TerminalText.escape(vm)
        let whenRunning = "  When koala list shows it Running: koala stop \(name) --wait"
        let (what, fix): (String, String)
        switch state {
        case "Stopping": (what, fix) = ("\(name) is already stopping", "  Wait for it: koala stop \(name) --wait")
        case "Starting": (what, fix) = ("\(name) is starting", whenRunning)
        case "Creating": (what, fix) = ("\(name) is being created", whenRunning)
        case "Deleting": (what, fix) = ("\(name) is being removed", "  See it go: koala list")
        default: return nil
        }
        return CLIHelp.wrapLine("koala: \(what); nothing was changed.", indent: 2)
            + CLIHelp.wrapLine(fix, indent: 4)
    }

    /// #501: `koala stop VM --wait` of a VM already stopping: said when the
    /// wait for that stop begins.
    public static func waitingForStop(vm: String) -> String {
        "koala: \(TerminalText.escape(vm)) is already stopping; waiting for that stop."
    }

    /// #501: how that stop ended, from the VM's state; "" when the VM is gone.
    public static func stopUnderWayEnded(vm: String, state: String) -> (lines: [String], status: Int32) {
        let name = TerminalText.escape(vm)
        switch state {
        case "Stopped": return (["\(name) stopped"], 0)
        // A VM whose cleanup policy is `remove` is removed once stopped.
        case "Deleting", "Deleted", "": return (["\(name) stopped and was removed (its cleanup policy)"], 0)
        case "TerminationUnknown":
            return (CLIHelp.wrapLine("koala: \(name)'s stop ended with its end unknown.", indent: 2)
                + CLIHelp.wrapLine("  Stop it again: koala stop \(name) --wait", indent: 4), 1)
        case "Failed":
            return (CLIHelp.wrapLine("koala: \(name) failed while stopping.", indent: 2)
                + CLIHelp.wrapLine("  Why: koala inspect \(name)", indent: 4), 1)
        default:
            return (CLIHelp.wrapLine("koala: \(name) is \(TerminalText.escape(state)) now, not Stopped.", indent: 2)
                + CLIHelp.wrapLine("  See it: koala inspect \(name)", indent: 4), 1)
        }
    }

    /// `koala logs VM` of a running VM with no main command (an environment).
    public static func noMainCommand(vm: String) -> [String] {
        let vm = TerminalText.escape(vm)
        return CLIHelp.wrapLine("koala: \(vm) has no main command (an environment VM), so it has no output of its own.",
                                indent: 2)
            + CLIHelp.wrapLine("  An exec's output: koala logs \(vm) --execution ID; the console: koala logs \(vm) --serial",
                               indent: 4)
    }
}

/// C32: `koala volume list`. VMS counts the VMs that name a volume; IN USE
/// is a lease: a running VM (or an operation) holds it, so it can't be
/// removed now.
public enum VolumeListing {
    public static func table(_ items: [[String: Any]]) -> [String] {
        func mib(_ value: Any?) -> String { (value as? NSNumber).map { "\($0.int64Value / (1 << 20)) MiB" } ?? "-" }
        let rows = items.map { item -> [String] in
            ["\(item["name"] ?? "-")", "\(item["state"] ?? "-")", mib(item["capacityBytes"]),
             mib(item["allocatedBytes"]), "\((item["attachments"] as? [Any])?.count ?? 0)",
             item["leased"] as? Bool == true ? "yes" : "no"]
        }
        return TemplateListing.table(["NAME", "STATE", "CAPACITY", "USED", "VMS", "IN USE"], rows)
    }
}

/// C33: a job that ended before its command started.
public enum JobText {
    static let meanings = [
        "BOOT_FAILED": "the VM didn't boot",
        "EXEC_START_FAILED": "the command couldn't start; is it in the image?",
        "IMAGE_INCOMPATIBLE": "the image has no variant for this computer",
        "IMAGE_PREPARATION_FAILED": "the image couldn't be fetched or prepared; the manager's log says why",
        "RESOURCE_ADMISSION_FAILED": "not enough memory or disk for a new VM; see koala system info",
        "GRANT_REQUIRED": "a shared folder wasn't approved",
        "EXECUTION_CANCELLED": "it was cancelled",
    ]

    public static func notStarted(code: String?) -> [String] {
        let code = code ?? "JOB_FAILED"
        let meaning = meanings[code].map { " (\($0))" } ?? ""
        return CLIHelp.wrapLine("koala: the job failed before its command ran: \(TerminalText.escape(code))"
                                + "\(meaning); nothing is left", indent: 2)
    }
}
