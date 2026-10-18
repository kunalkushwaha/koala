/// S04A2B1: a finished operation as `--wait` prints it: `STATE ID [CODE][: REASON]`.
/// It is one line unless the reason takes it past 100 columns; then the reason
/// wraps, continuing two spaces in, so `CODE: reason` stays together. Every
/// value from the manager is escaped.
public enum OperationText {
    public static let width = 100

    public static func finished(state: String, id: String, code: String?, reason: String?) -> [String] {
        var first = "\(TerminalText.escape(state)) \(TerminalText.escape(id))"
        if let code { first += " \(TerminalText.escape(code))" }
        return line(first, reason: reason)
    }

    /// HEAD (already escaped), then `: REASON` (escaped here), wrapped the same way.
    public static func line(_ head: String, reason: String?) -> [String] {
        guard let reason, !reason.isEmpty else { return [head] }
        return CLIHelp.wrap(TerminalText.escape(reason), first: head + ": ", indent: 2, width: width)
    }
}
