import Foundation

/// C32: why a copy failed, for the codes the guest's helper reports alone.
public enum CopyText {
    /// The guest's `TRANSFER_IO` carries no errno; a full disk is the usual
    /// cause when copying in. A copy is staged and published whole (W09A2B),
    /// so a failed one leaves nothing behind.
    public static func guestIO(vm: String, toGuest: Bool) -> String {
        let vm = TerminalText.escape(vm)
        return toGuest
            ? "the VM couldn't write the copy, usually because its disk is full; nothing was changed. "
                + "See: koala exec \(vm) -- df -h"
            : "the VM couldn't read a file to copy; nothing was changed. See: koala exec \(vm) -- ls -l PATH"
    }
}
