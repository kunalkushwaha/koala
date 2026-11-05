import Foundation

/// B01B1: `koala policy inspect` in words. Each entry is a label and its
/// lines; the caller escapes them for the terminal (they hold policy text).
extension BrokerPolicy {
    public func describe() -> [(label: String, lines: [String])] {
        var entries: [(String, [String])] = []
        if let template {
            entries.append(("template", ["\(template.name) v\(template.version) (groups: \(template.groups.joined(separator: ", ")))"]))
        } else {
            entries.append(("template", ["none (written by hand)"]))
        }
        entries.append(("service", [origin.text + (pinSHA256 == nil ? "" : ", only with its pinned certificate")
                                    + (plainHTTP ? ", plain HTTP (no key)" : "")]))
        // C28A: the keys; where they go is in "adds".
        entries.append(("key", [keys.isEmpty ? "none"
                                : keys.keys.sorted().map { "\($0): credential \(keys[$0]!)" }.joined(separator: "; ")]))
        if !additions.isEmpty {
            entries.append(("adds", additions.map { addition in
                let value = addition.value.map {
                    switch $0 {
                    case .literal(let text): text
                    case .key(let name): "<key \(name)>"
                    case .keyBase64(let name): "<key \(name), base64>"
                    case .mint(let name): "<token from \(name)>"
                    }
                }.joined()
                return addition.placeDescription + ": " + value
            }))
        }
        if !warnings.isEmpty { entries.append(("warnings", warnings)) }
        // C28B: each minter, and the request it makes.
        for name in mints.keys.sorted() {
            let minter = mints[name]!
            guard case .githubApp(let app) = minter.kind else { continue }
            entries.append(("mints", ["\(name): a GitHub App token for app \(app.appId), installation \(app.installationId)",
                                      "signed with key \(minter.key), from \(minter.method) \(minter.path)"]))
        }
        for name in mints.keys.sorted() {
            guard case .githubApp(let app) = mints[name]!.kind else { continue }
            entries.append(("repos", [app.repositories?.joined(separator: ", ") ?? "all of the installation's"]))
            entries.append(("token can", [app.permissions.map { $0.keys.sorted().map { "\($0): \(app.permissions![$0]!)" }
                .joined(separator: ", ") } ?? "all the installation's permissions"]))
        }
        let width = rules.map(\.method.count).max() ?? 0
        entries.append(("allows", rules.flatMap { rule in
            // C29: a key in the path reads as in "adds".
            let path = rule.path.replacingOccurrences(of: #"\{key:([^}|]*)(\|base64)?\}"#, with: "<key $1>",
                                                      options: .regularExpression)
            return Self.ruleLines(rule.method.padding(toLength: width, withPad: " ", startingAt: 0) + " " + path,
                                  params: rule.params.keys.sorted().map { "{\($0)}: \(rule.params[$0]!.sorted().joined(separator: ", "))" },
                                  query: rule.query.sorted())
        }))
        for field in fieldAllow.keys.sorted() {
            entries.append((field == "model" ? "models" : "\(field) only", [fieldAllow[field]!.sorted().joined(separator: ", ")]))
        }
        let size = maxBodyBytes % (1 << 20) == 0 ? "\(maxBodyBytes >> 20) MiB" : "\(maxBodyBytes / 1024) KiB"
        entries.append(("body", wrap("up to \(size) of " + contentTypes.sorted().joined(separator: ", "))))
        entries.append(("headers", wrap("sent: " + requestHeaders.sorted().joined(separator: ", "))
                        + wrap("returned: " + responseHeaders.sorted().joined(separator: ", "))))
        entries.append(("per VM", ["\(perVM.requestsPerMinute) requests a minute, \(perVM.concurrency) at a time",
                                   "\(perVM.responseMiB) MiB a response, \(perVM.timeoutSeconds) s a request, "
                                   + "\(perVM.idleSeconds) s idle"]))
        if !guestEnvironment.isEmpty {
            entries.append(("in the VM", guestEnvironment.keys.sorted().map { "\($0)=\(guestEnvironment[$0]!)" }))
        }
        return entries
    }

    /// C29: lines fit beside the 13-column label, within 100 columns.
    static let lineWidth = 87

    /// Comma-separated text in lines that fit beside the label, cut after
    /// commas; continuation lines are indented 2.
    private func wrap(_ text: String) -> [String] {
        var lines: [String] = [], line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            if !line.isEmpty, line.count + 1 + word.count > Self.lineWidth { lines.append(line); line = "  " + word }
            else { line += (line.isEmpty ? "" : " ") + word }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    /// C29: one rule in lines that fit beside the label: its method and path,
    /// then its parameters, then its query; a long list breaks after "; " or
    /// "&", and continuation lines are indented 2.
    static func ruleLines(_ head: String, params: [String], query: [String]) -> [String] {
        var lines = [head]
        func add(_ piece: String, after gap: String) {
            if lines[lines.count - 1].count + gap.count + piece.count <= lineWidth { lines[lines.count - 1] += gap + piece }
            else { lines.append("  " + piece) }
        }
        for (index, param) in params.enumerated() {
            add((index == 0 ? "(" : "") + param + (index == params.count - 1 ? ")" : ";"), after: index == 0 ? "  " : " ")
        }
        for (index, name) in query.enumerated() {
            add((index == 0 ? "?" : "") + name + (index == query.count - 1 ? "" : "&"), after: index == 0 ? "  " : "")
        }
        return lines
    }
}
