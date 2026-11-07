import Foundation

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
        // C32A: a closing `Fix: COMMAND` or `See: COMMAND` (C37: or
        // `Follow it: COMMAND`) is copied whole,
        // so it starts its own line when the reason wraps, and isn't split
        // even when longer than a line (as a long word isn't).
        if head.count + 2 + text.count > width,
           let marker = [" Fix: ", " See: ", " Follow it: "].compactMap({ text.range(of: $0, options: .backwards) })
               .max(by: { $0.lowerBound < $1.lowerBound }) {
            let tail = String(text[text.index(after: marker.lowerBound)...])
            return CLIHelp.wrap(String(text[..<marker.lowerBound]), first: head + ": ", indent: 2, width: width)
                + ["  " + tail]
        }
        return CLIHelp.wrap(text, first: head + ": ", indent: 2, width: width)
    }
}

/// C37 (#413): a VM name that resolves to nothing, when its latest create is
/// still running or failed in the last day: said instead of a bare 404.
public enum MissingVMText {
    public static func lines(name: String, latest: [String: Any]?, now: Date = Date()) -> [String]? {
        guard let operation = latest, let id = operation["operationId"] as? String,
              let state = operation["state"] as? String else { return nil }
        let vm = TerminalText.escape(name)
        switch state {
        case "pending", "running":
            return OperationText.line("koala: no VM is named \(vm) yet",
                                      reason: "its create is still running. Follow it: koala operation inspect \(id) --wait")
        case "failed":
            guard let text = operation["completedAt"] as? String, let at = parse(text),
                  now.timeIntervalSince(at) <= 24 * 60 * 60 else { return nil }
            let code = operation["errorCode"] as? String ?? "FAILED"
            let reason = (operation["result"] as? [String: Any])?["reason"] as? String
            // Without a reason, the code's meaning (C33's, as `koala run` says it).
            let meaning = JobText.meanings[code].map { " (\($0))" } ?? ""
            return OperationText.line(
                "koala: no VM is named \(vm); its create failed \(ago(at, now))",
                reason: reason.map { "\(code): \($0)" } ?? "\(code)\(meaning). See: koala operation inspect \(id)")
        default:
            return nil
        }
    }

    /// `12 s ago`, `3 min ago`, `2 h ago`.
    static func ago(_ date: Date, _ now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        return "\(seconds / 3600) h ago"
    }

    static func parse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
