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
        let key: String
        switch scheme {
        case .none: key = "none"
        case .configured:
            // C28A: a v2 policy's keys; where they go is in "adds".
            key = keys.keys.sorted().map { "\($0): credential \(keys[$0]!)" }.joined(separator: "; ")
        case .bearer: key = "credential \(credentialName ?? "-"), sent as a bearer token"
        case .header(let header): key = "credential \(credentialName ?? "-"), sent in the \(header) header"
        case .basic: key = "credential \(credentialName ?? "-"), sent as basic authentication"
        case .query(let parameter): key = "credential \(credentialName ?? "-"), sent as the \(parameter) query parameter"
        case .path: key = "credential \(credentialName ?? "-"), sent in the URL path, at {credential}"
        case .authorization(let type): key = "credential \(credentialName ?? "-"), sent as Authorization: \(type) …"
        case .githubApp(let app):
            key = "credential \(credentialName ?? "-"), a GitHub App key: requests carry a 1-hour token minted for "
                + "app \(app.appId), installation \(app.installationId)"
        }
        entries.append(("key", [key]))
        if version == 2, !additions.isEmpty {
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
        if version == 2 {
            // C28B: each minter, and the request it makes.
            for name in mints.keys.sorted() {
                let minter = mints[name]!
                guard case .githubApp(let app) = minter.kind else { continue }
                entries.append(("mints", ["\(name): a GitHub App token for app \(app.appId), installation \(app.installationId)",
                                          "signed with key \(minter.key), from \(minter.method) \(minter.path)"]))
            }
        }
        for name in mints.keys.sorted() {
            guard case .githubApp(let app) = mints[name]!.kind else { continue }
            entries.append(("repos", [app.repositories?.joined(separator: ", ") ?? "all of the installation's"]))
            entries.append(("token can", [app.permissions.map { $0.keys.sorted().map { "\($0): \(app.permissions![$0]!)" }
                .joined(separator: ", ") } ?? "all the installation's permissions"]))
        }
        let width = rules.map(\.method.count).max() ?? 0
        entries.append(("allows", rules.map { rule in
            var line = rule.method.padding(toLength: width, withPad: " ", startingAt: 0) + " " + rule.path
            let params = rule.params.keys.sorted().map { "{\($0)}: \(rule.params[$0]!.sorted().joined(separator: ", "))" }
            if !params.isEmpty { line += "  (" + params.joined(separator: "; ") + ")" }
            if !rule.query.isEmpty { line += "  ?" + rule.query.sorted().joined(separator: "&") }
            return line
        }))
        for field in fieldAllow.keys.sorted() {
            entries.append((field == "model" ? "models" : "\(field) only", [fieldAllow[field]!.sorted().joined(separator: ", ")]))
        }
        entries.append(("body", ["up to \(maxBodyBytes / 1024) KiB of " + contentTypes.sorted().joined(separator: ", ")]))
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

    /// Comma-separated text in lines of at most 64 characters, cut after commas.
    private func wrap(_ text: String) -> [String] {
        var lines: [String] = [], line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            if !line.isEmpty, line.count + 1 + word.count > 64 { lines.append(line); line = "  " + word }
            else { line += (line.isEmpty ? "" : " ") + word }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }
}
