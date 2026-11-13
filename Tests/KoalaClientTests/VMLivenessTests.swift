import Testing
@testable import KoalaClient

/// C60 (#489): a VM with no worker doesn't keep the manager from stopping;
/// one that may have a worker, or is still being created, does.
@Test func onlyAVMThatMayHaveAWorkerKeepsTheManagerRunning() {
    let states = ["Creating", "Stopped", "Starting", "Running", "Degraded", "Stopping",
                  "TerminationUnknown", "Failed", "Deleting", "Deleted"]
    let vms: [[String: Any]] = states.map { ["name": $0.lowercased(), "observedState": $0] }
    let live = VMLiveness.live(vms).compactMap { $0["observedState"] as? String }
    #expect(live == ["Creating", "Starting", "Running", "Degraded", "Stopping", "TerminationUnknown"])
    // A VM whose state is missing counts as live: unknown is never quiet.
    #expect(VMLiveness.live([["name": "x"]]).count == 1)
}
