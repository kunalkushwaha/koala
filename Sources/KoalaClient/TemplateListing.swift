import Foundation

/// W16: the human views of `koala template list`, `koala policy templates`
/// and `koala policy templates NAME`. Aligned tables, and W12's labelled
/// layout for one template. Every value is escaped; `--json` is the machine
/// form.
public enum TemplateListing {
    public struct VMRow: Sendable, Equatable {
        public let name: String
        public let version: Int
        public let downloaded: Bool
        public let description: String

        public init(name: String, version: Int, downloaded: Bool, description: String) {
            self.name = name; self.version = version; self.downloaded = downloaded; self.description = description
        }
    }

    public struct PolicyRow: Sendable, Equatable {
        public let name: String
        public let version: Int
        public let downloaded: Bool
        public let description: String
        public let origin: String
        public let scheme: String
        public let groups: [String]
        public let defaultGroups: [String]
        public let modelField: String?

        public init(name: String, version: Int, downloaded: Bool, description: String, origin: String, scheme: String,
                    groups: [String], defaultGroups: [String], modelField: String?) {
            self.name = name; self.version = version; self.downloaded = downloaded; self.description = description
            self.origin = origin; self.scheme = scheme; self.groups = groups; self.defaultGroups = defaultGroups
            self.modelField = modelField
        }
    }

    /// Wrapped text stays within this many columns.
    public static let width = 100

    // MARK: koala policy templates

    public static func policyTable(_ rows: [PolicyRow]) -> [String] {
        table(["NAME", "VERSION", "SERVICE", "KEY", "DEFAULT GROUPS"], rows.map {
            [$0.name, version($0.version, $0.downloaded), host($0.origin), keyShort($0.scheme),
             $0.defaultGroups.joined(separator: ", ")]
        }) + ["", "Details: koala policy templates NAME"]
    }

    /// `koala policy templates NAME`.
    public static func policyDetails(_ row: PolicyRow) -> [String] {
        var use = "koala policy create NAME --template \(row.name)"
        if row.modelField != nil { use += " --model M" }
        if row.scheme == "github-app" { use += " --app-id ID --installation-id ID --repo OWNER/NAME" }
        let others = row.groups.filter { !row.defaultGroups.contains($0) }.sorted()
        var entries: [InspectRenderer.Entry] = [
            ("about", wrap(row.description, width - 13)),
            ("service", [row.origin]),
            ("key", [keyLong(row.scheme)]),
        ]
        if let field = row.modelField { entries.append(("--model", ["pins the \"\(field)\" field"])) }
        entries.append(("groups", [(row.defaultGroups.map { $0 + " (default)" } + others).joined(separator: ", ")]))
        entries.append(("use", [use]))
        return InspectRenderer.labeled(title: "\(row.name) v\(row.version) (\(row.downloaded ? "downloaded" : "built in"))",
                                       entries)
    }

    // MARK: koala template list

    public static func templateList(vm: [VMRow], policy: [PolicyRow]) -> [String] {
        var out = ["VM templates (koala create NAME --template T)"]
        out += table(["NAME", "VERSION", "DESCRIPTION"],
                     vm.map { [$0.name, version($0.version, $0.downloaded), $0.description] }, wrapLast: true)
        out += ["", "Policy templates (koala policy create NAME --template T)"]
        out += table(["NAME", "VERSION", "SERVICE"], policy.map { [$0.name, version($0.version, $0.downloaded), host($0.origin)] })
        return out + ["", "Details: koala template inspect T, koala policy templates NAME"]
    }

    // MARK: Parts

    static func version(_ version: Int, _ downloaded: Bool) -> String {
        "v\(version)" + (downloaded ? " (downloaded)" : "")
    }

    /// `https://api.openai.com` → `api.openai.com`; a port is kept.
    static func host(_ origin: String) -> String {
        guard let url = URL(string: origin), let host = url.host else { return origin }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    static func keyShort(_ scheme: String) -> String {
        ["none": "none", "bearer": "bearer token", "header": "header", "basic": "basic auth", "query": "query",
         "path": "URL path", "authorization": "Authorization", "github-app": "GitHub App"][scheme] ?? scheme
    }

    static func keyLong(_ scheme: String) -> String {
        ["none": "none", "bearer": "a bearer token", "header": "in a header", "basic": "basic authentication",
         "query": "in the query", "path": "in the URL path", "authorization": "in the Authorization header",
         "github-app": "a GitHub App key, sent as 1-hour tokens it mints"][scheme] ?? scheme
    }

    /// Columns two spaces apart; the last column isn't padded. With
    /// `wrapLast`, the last column wraps under itself within `width`.
    static func table(_ header: [String], _ rows: [[String]], wrapLast: Bool = false) -> [String] {
        let cells = ([header] + rows).map { $0.map(TerminalText.escape) }
        let widths = (0..<header.count).map { column in cells.map { $0[column].count }.max() ?? 0 }
        let indent = widths.dropLast().reduce(0) { $0 + $1 + 2 }
        var out: [String] = []
        for row in cells {
            let lead = zip(row.dropLast(), widths).map { $0.padding(toLength: $1 + 2, withPad: " ", startingAt: 0) }.joined()
            let last = row.last ?? ""
            let pieces = wrapLast && indent + last.count > width ? wrap(last, max(20, width - indent)) : [last]
            out.append(lead + pieces[0])
            out += pieces.dropFirst().map { String(repeating: " ", count: indent) + $0 }
        }
        return out.map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
    }

    /// Words joined into lines of at most `width` characters (a longer word
    /// stays whole).
    static func wrap(_ text: String, _ width: Int) -> [String] {
        var lines: [String] = [], line = ""
        for word in text.split(separator: " ") {
            if line.isEmpty { line = String(word) }
            else if line.count + 1 + word.count <= width { line += " " + word }
            else { lines.append(line); line = String(word) }
        }
        return lines + (line.isEmpty && !lines.isEmpty ? [] : [line])
    }
}
