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
        let text = TerminalText.escape(reason)
        // C32A: a closing `Fix: COMMAND` or `See: COMMAND` is copied whole,
        // so it starts its own line when the reason wraps, and isn't split
        // even when longer than a line (as a long word isn't).
        if head.count + 2 + text.count > width,
           let marker = [" Fix: ", " See: "].compactMap({ text.range(of: $0, options: .backwards) })
               .max(by: { $0.lowerBound < $1.lowerBound }) {
            let tail = String(text[text.index(after: marker.lowerBound)...])
            return CLIHelp.wrap(String(text[..<marker.lowerBound]), first: head + ": ", indent: 2, width: width)
                + ["  " + tail]
        }
        return CLIHelp.wrap(text, first: head + ": ", indent: 2, width: width)
    }
}
