import Foundation

/// B01F2: the text of `koala policy suggest`. Values come from the broker
/// (requests a guest made) and the policy; the table escapes every one.
public enum PolicySuggestListing {
    /// One suggestion as the table shows it.
    public struct Row: Sendable {
        public let requests: [String]
        public let count: Int
        public let lastSeen: String
        public let change: String
        public init(requests: [String], count: Int, lastSeen: String, change: String) {
            self.requests = requests; self.count = count; self.lastSeen = lastSeen; self.change = change
        }
    }

    public static let notRunning = "The broker isn't running; it records refused requests while it runs."
    /// Requests longer than this are cut, and a longer word in a suggestion
    /// (a path) is split, so every line stays within 100 columns.
    static let requestWidth = 36
    static let wordWidth = 30

    /// `09:40` today, else `Oct 29 09:40`, in the local time zone.
    public static func clock(_ iso: String?, now: Date = Date(), zone: TimeZone = .current) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let iso, let date = fractional.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return "-" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = zone
        format.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "MMM d HH:mm"
        return format.string(from: date)
    }

    /// The title, the table and, when some were left out, a note.
    public static func lines(policy: String, since: String, rows: [Row], skipped: Int) -> [String] {
        let since = TerminalText.escape(since)
        guard !rows.isEmpty else {
            return ["No refused requests for \(TerminalText.escape(policy)) since \(since)."]
                + (skipped > 0 ? [skippedNote(skipped)] : [])
        }
        var out = ["Refused by \(TerminalText.escape(policy)) since \(since) (kept in the broker's memory)"]
        out += TemplateListing.table(["#", "REQUEST", "TIMES", "LAST", "SUGGESTION"], rows.enumerated().map { index, row in
            var request = row.requests.first ?? "-"
            if request.count > requestWidth { request = String(request.prefix(requestWidth - 1)) + "…" }
            if row.requests.count > 1 { request += " +\(row.requests.count - 1)" }
            let change = row.change.split(separator: " ").flatMap { word -> [String] in
                stride(from: 0, to: word.count, by: wordWidth).map { start in
                    let from = word.index(word.startIndex, offsetBy: start)
                    return String(word[from..<(word.index(from, offsetBy: wordWidth, limitedBy: word.endIndex) ?? word.endIndex)])
                }
            }.joined(separator: " ")
            return ["\(index + 1)", request, "\(row.count)", row.lastSeen, change]
        }, wrapLast: true)
        if skipped > 0 { out.append(skippedNote(skipped)) }
        return out
    }

    static func skippedNote(_ count: Int) -> String {
        "\(count) more refused \(count == 1 ? "request was" : "requests were") too long to keep "
            + "(a path over 256 bytes or a value over 128)"
    }

    /// C30: whether to ask. Stdin must be a terminal too: `suggest` reads
    /// nothing from it, so a redirected stdin means no person is there to
    /// answer on `/dev/tty`.
    public static func asks(stdin: Bool, stdout: Bool, terminal: Bool) -> Bool {
        stdin && stdout && terminal
    }

    /// Said when nothing can be asked: the list only.
    public static func listOnly(_ policy: String) -> String {
        "Nothing was changed. To choose, run it in a terminal: koala policy suggest \(TerminalText.escape(policy))"
    }
}
