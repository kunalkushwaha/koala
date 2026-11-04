import Foundation
import KoalaBroker
import KoalaClient

/// B01A2c: `koala policy …`, broker policies. The manager validates again
/// with the same parser before storing and pushing a policy.
extension Runner {
    private func readPolicyFile() throws -> (BrokerPolicy, Data) {
        let path = command.file!
        let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: path))
        guard data.count <= 64 * 1024 else { throw PolicyError("a policy file is at most 64 KiB") }
        return (try BrokerPolicy.parse(data), data)
    }

    func policyValidate() throws -> Int32 {
        do {
            let (policy, _) = try readPolicyFile()
            if command.json {
                emit(jsonText(["valid": true, "name": policy.name, "warnings": policy.warnings]))
            } else {
                emit("valid policy \(policy.name)")
                policy.warnings.forEach { say("warning: \(TerminalText.escape($0))") }
            }
            return 0
        } catch let error as PolicyError {
            say("koala: invalid policy: \(TerminalText.escape(error.description))")
            return 1
        }
    }

    /// C28A: `koala policy convert (NAME | -f FILE)`: the policy as version 2,
    /// on stdout; it enforces exactly what the original does.
    func policyConvert() async throws -> Int32 {
        do {
            let policy: BrokerPolicy
            if command.file != nil {
                (policy, _) = try readPolicyFile()
            } else {
                policy = try BrokerPolicy.parse(try await client.policy(name: command.arguments[0]))
            }
            let document = try policy.v2Document()
            guard try BrokerPolicy.parse(document).enforcesSameAs(policy) else {
                throw PolicyError("the converted policy would enforce something else; nothing was printed")
            }
            FileHandle.standardOutput.write(document)
            return 0
        } catch let error as PolicyError {
            say("koala: cannot convert: \(TerminalText.escape(error.description))")
            return 1
        }
    }

    func policyAdd() async throws -> Int32 {
        let policy: BrokerPolicy, data: Data
        do { (policy, data) = try readPolicyFile() } catch let error as PolicyError {
            say("koala: invalid policy: \(TerminalText.escape(error.description))")
            return 1
        }
        let reply = try await client.putPolicy(name: policy.name, document: data)
        if command.json { emit(jsonText(reply)); return 0 }
        if let error = reply["error"] as? String {
            PolicyListing.storedNotLoaded("policy \(TerminalText.escape(policy.name)) stored, not loaded", reason: error)
                .forEach(say)
        } else {
            say("policy \(TerminalText.escape(policy.name)) stored" + ((reply["disabled"] as? Bool == true) ? " (disabled)" : ""))
        }
        policy.warnings.forEach { say("warning: \(TerminalText.escape($0))") }
        // C28A: a policy may use several keys; name each one not stored yet.
        for credential in policy.credentialNames where !(try await credentialExists(credential)) {
            say("credential \(TerminalText.escape(credential)) is not stored: koala credential set \(TerminalText.escape(credential))")
        }
        return 0
    }

    /// B01A2b2: a table, `NAME  STATE  TEMPLATE`; STATE says when the
    /// broker couldn't load a policy (`koala policy check` says why).
    func policyList() async throws -> Int32 {
        let reply = try await client.policies()
        if command.json { emit(jsonText(reply)); return 0 }
        let policies = reply["policies"] as? [[String: Any]] ?? []
        PolicyListing.table(policies, templates: Self.templateTexts(policies)).forEach(emit)
        return 0
    }

    /// B01A2b2 (#218): `koala policy check`, which reads every policy's
    /// credential again; macOS may ask whether koala-broker may use one.
    func policyCheck() async throws -> Int32 {
        if command.json { emit(jsonText(try await client.checkPolicies())); return 0 }
        let listed = (try await client.policies())["policies"] as? [[String: Any]] ?? []
        #if os(macOS)
        if PolicyListing.usesCredentials(listed) { say(PolicyListing.checkNote) }
        #endif
        let policies = (try await client.checkPolicies())["policies"] as? [[String: Any]] ?? []
        PolicyListing.table(policies, templates: Self.templateTexts(policies), pointer: false).forEach(emit)
        let reasons = PolicyListing.reasons(policies)
        if !reasons.isEmpty { emit(""); reasons.forEach(emit) }
        return 0
    }

    /// B01F1: `koala policy test`, a dry run of one request: the broker's own
    /// checks, run here on the stored policy or a draft. Nothing is sent and
    /// no key is read. Exits 0 if allowed, 1 if refused.
    func policyTest() async throws -> Int32 {
        let count = command.arguments.count
        let method = command.arguments[count - 2], target = command.arguments[count - 1]
        let policy: BrokerPolicy
        var state: String?
        if command.file != nil {
            do { (policy, _) = try readPolicyFile() } catch let error as PolicyError {
                say("koala: invalid policy: \(TerminalText.escape(error.description))")
                return 1
            }
        } else {
            let name = command.arguments[0]
            do { policy = try BrokerPolicy.parse(try await client.policy(name: name)) } catch let error as PolicyError {
                say("koala: stored policy \(TerminalText.escape(name)) is invalid: \(TerminalText.escape(error.description)); "
                    + "nothing was tested; see koala policy check")
                return 1
            }
            let listed = ((try? await client.policies())?["policies"] as? [[String: Any]] ?? [])
                .first { $0["name"] as? String == name }
            if listed?["disabled"] as? Bool == true {
                state = "disabled: the broker refuses every request until koala policy enable \(name)"
            } else if listed?["loaded"] as? Bool == false {
                state = "not loaded: " + ((listed?["reason"] as? String) ?? "see koala policy check")
            }
        }
        let fields = command.models.map { (name: "model", value: $0) } + command.fields.map { (name: $0.name, value: $0.value) }
        let result = policy.test(method: method, target: target, fields: fields)
        if command.json {
            emit(jsonText(result.json(policy: policy.name, method: method, target: target)))
        } else {
            InspectRenderer.labeled(title: result.title(policy: policy.name, method: method, target: target),
                                    result.entries(policy: policy, state: state)).forEach(emit)
        }
        return result.allowed ? 0 : 1
    }

    /// B01F2: `koala policy suggest`: the requests the broker refused under
    /// a policy, each with the smallest change that would allow it. In a
    /// terminal it asks for each and applies the approved ones (`PUT`, as
    /// `policy add`), then tests those requests again; otherwise it lists.
    func policySuggest() async throws -> Int32 {
        let name = command.arguments[0]
        let document = try await client.policy(name: name)
        let policy: BrokerPolicy
        do { policy = try BrokerPolicy.parse(document) } catch let error as PolicyError {
            say("koala: stored policy \(TerminalText.escape(name)) is invalid: \(TerminalText.escape(error.description)); "
                + "nothing was changed; see koala policy check")
            return 1
        }
        let reply = try await client.policyRefusals(name: name)
        let running = reply["running"] as? Bool == true
        let suggestions = policy.suggestions(for: reply["refusals"] as? [[String: Any]] ?? [], document: document)
        if command.json {
            emit(jsonText(["policy": name, "running": running, "since": reply["since"] ?? NSNull(),
                           "skipped": reply["skipped"] ?? 0,
                           "suggestions": suggestions.map { item -> [String: Any] in
                               ["requests": item.requests.map(\.text), "count": item.count, "lastSeen": item.lastSeen,
                                "change": item.change, "applicable": item.edit != nil]
                           }]))
            return 0
        }
        guard running else { emit(PolicySuggestListing.notRunning); return 0 }
        let rows = suggestions.map {
            PolicySuggestListing.Row(requests: $0.requests.map(\.text), count: $0.count,
                                     lastSeen: PolicySuggestListing.clock($0.lastSeen), change: $0.change)
        }
        PolicySuggestListing.lines(policy: name, since: PolicySuggestListing.clock(reply["since"] as? String),
                                   rows: rows, skipped: reply["skipped"] as? Int ?? 0).forEach(emit)
        let offered = suggestions.enumerated().filter { $0.element.edit != nil }
        guard !offered.isEmpty else { return 0 }
        guard isatty(1) == 1, Self.hasTerminal() else { emit(""); emit(PolicySuggestListing.listOnly(name)); return 0 }

        emit("")
        var approved: [PolicySuggestion] = []
        for (index, item) in offered {
            switch Self.confirm("Add \(index + 1), \(TerminalText.escape(item.change))? [y/N] ") {
            case .yes: approved.append(item)
            case .no where interrupt.raised: say("koala: nothing was changed"); return 130
            default: break
            }
        }
        guard !approved.isEmpty else { emit("Nothing was changed."); return 0 }
        let updated: Data, next: BrokerPolicy
        do {
            updated = try BrokerPolicy.apply(approved.compactMap(\.edit), to: document)
            next = try BrokerPolicy.parse(updated)
        } catch let error as PolicyError {
            say("koala: the changes make an invalid policy: \(TerminalText.escape(error.description)); nothing was changed")
            return 1
        }
        let stored = try await client.putPolicy(name: name, document: updated)
        emit("policy \(TerminalText.escape(name)) updated: \(approved.count) \(approved.count == 1 ? "change" : "changes")")
        if let error = stored["error"] as? String {
            PolicyListing.storedNotLoaded("policy \(TerminalText.escape(name)) stored, not loaded", reason: error).forEach(say)
        }
        for request in approved.flatMap(\.requests) {
            let result = next.test(method: request.method, target: request.target, fields: request.fields)
            emit("  \(TerminalText.escape(request.text)): "
                 + (result.allowed ? "now allowed by rule \(result.ruleIndex ?? 0)"
                    : "still refused: \(TerminalText.escape(result.reason ?? "refused"))"))
        }
        if let template = policy.template {
            emit("From template \(TerminalText.escape(template.name)) v\(template.version): "
                 + "koala policy upgrade shows these additions as edits.")
        }
        return 0
    }

    /// Each policy's template and version, and a newer version if this koala
    /// knows one.
    static func templateTexts(_ policies: [[String: Any]]) -> [String: String] {
        var texts: [String: String] = [:]
        for item in policies {
            guard let policy = item["name"] as? String, let template = item["template"] as? [String: Any],
                  let name = template["name"] as? String, let version = template["version"] as? Int else { continue }
            var text = "\(name) v\(version)"
            if let current = TemplateCatalog.current.policy[name]?.template, current.version > version {
                text += " (v\(current.version) available: koala policy upgrade)"
            }
            texts[policy] = text
        }
        return texts
    }

    /// B01B1: `koala policy templates [NAME]`, the templates compiled into
    /// this koala, or downloaded and newer (W15): a table, or one template's
    /// details (W16).
    func policyTemplates() -> Int32 {
        let templates = TemplateCatalog.current.policy.values.sorted { $0.template.name < $1.template.name }
        if let name = command.arguments.first {
            guard let (template, downloaded) = TemplateCatalog.current.policy[name] else {
                say("koala: no template \(TerminalText.escape(name)); see koala policy templates")
                return 1
            }
            if command.json { emit(jsonText(Self.policyTemplateJSON(template, downloaded: downloaded))); return 0 }
            TemplateListing.policyDetails(Self.policyTemplateRow(template, downloaded: downloaded)).forEach(emit)
            return 0
        }
        if command.json {
            emit(jsonText(["templates": templates.map { Self.policyTemplateJSON($0.template, downloaded: $0.downloaded) }]))
            return 0
        }
        TemplateListing.policyTable(templates.map { Self.policyTemplateRow($0.template, downloaded: $0.downloaded) })
            .forEach(emit)
        return 0
    }

    static func policyTemplateJSON(_ template: PolicyTemplate, downloaded: Bool) -> [String: Any] {
        ["name": template.name, "version": template.version, "description": template.description,
         "source": downloaded ? "downloaded" : "built-in",
         "scheme": template.scheme, "origin": template.defaultOrigin, "groups": template.groups,
         "defaultGroups": template.defaultGroups, "modelField": template.modelField ?? NSNull()]
    }

    static func policyTemplateRow(_ template: PolicyTemplate, downloaded: Bool) -> TemplateListing.PolicyRow {
        .init(name: template.name, version: template.version, downloaded: downloaded, description: template.description,
              origin: template.defaultOrigin, scheme: template.scheme, groups: template.groups,
              defaultGroups: template.defaultGroups, modelField: template.modelField)
    }

    /// B01B1: `koala policy create NAME --template T …`. Renders locally (bad
    /// input fails before anything is stored), then sets or reuses the
    /// credential, then stores the policy.
    func policyCreate() async throws -> Int32 {
        let name = command.arguments[0], templateName = command.template!
        guard let template = TemplateCatalog.current.policy[templateName]?.template else {
            say("koala: no template \(TerminalText.escape(templateName)); see koala policy templates")
            return 1
        }
        let document: Data, policy: BrokerPolicy
        do {
            let repos = command.repos.map { $0.split(separator: "/").map(String.init) }
            document = try template.render(.init(
                name: name, credential: command.credential, origin: command.origin, tlsPin: command.tlsPin,
                groups: command.allow.isEmpty ? nil : command.allow, models: command.models,
                appId: command.appId, installationId: command.installationId,
                owners: repos.map { $0[0] }, repositories: repos.map { $0[1] }))
            policy = try BrokerPolicy.parse(document)
        } catch let error as PolicyError {
            say("koala: invalid policy: \(TerminalText.escape(error.description))")
            return 1
        }
        if command.printOnly {
            FileHandle.standardOutput.write(document)
            return 0
        }
        let names = (try await client.policies())["policies"] as? [[String: Any]] ?? []
        if names.contains(where: { $0["name"] as? String == name }) && !command.replace {
            say("koala: policy \(TerminalText.escape(name)) exists; use --replace, or koala policy upgrade")
            return 1
        }
        var stored = false
        if let credential = policy.credentialName {
            let exists = try await credentialExists(credential)
            if command.valueStdin || !exists {
                guard var value = readValue(fromStdin: command.valueStdin, trimLine: false,
                                            prompt: "Key for credential \(credential): ") else {
                    return interrupt.raised ? 130 : 2
                }
                defer { SecretInput.wipe(&value) }
                if policy.mints.values.contains(where: { if case .githubApp = $0.kind { true } else { false } }) {
                    // B01C1: the App's PEM key, stored in the broker's form.
                    do { let stored = try GitHubAppKey.normalize(value); SecretInput.wipe(&value); value = stored } catch let error as PolicyError {
                        say("koala: \(TerminalText.escape(error.description)); nothing was stored")
                        return 1
                    }
                }
                var body = Data(value)
                defer { body.resetBytes(in: 0..<body.count) }
                _ = try await client.setCredential(name: credential, value: body)
                stored = true
            }
        }
        var reply = try await client.putPolicy(name: name, document: document)
        if command.json {
            reply["credential"] = policy.credentialName ?? NSNull()
            reply["credentialStored"] = stored
            reply["template"] = ["name": template.name, "version": template.version, "groups": policy.template?.groups ?? []]
            emit(jsonText(reply))
            return 0
        }
        let models = template.modelField.flatMap { policy.fieldAllow[$0] }.map { "; model " + $0.sorted().joined(separator: ", ") } ?? ""
        let credentialNote = policy.credentialName.map { stored ? "credential \($0) stored" : "using the existing credential \($0)" }
            ?? "no credential"
        say("policy \(TerminalText.escape(name)) created from \(template.name) v\(template.version) "
            + "(\(TerminalText.escape((policy.template?.groups ?? []).joined(separator: ", ") + models))); "
            + TerminalText.escape(credentialNote))
        if let error = reply["error"] as? String {
            PolicyListing.storedNotLoaded("koala: stored, not loaded", reason: error).forEach(say)
        }
        return 0
    }

    /// The manager answers 404 for a credential the broker does not have.
    func credentialExists(_ name: String) async throws -> Bool {
        do {
            return (try await client.credential(name: name))["exists"] as? Bool == true
        } catch KoalaClientError.api(let status, _, _, _, _, _) where status == 404 {
            return false
        }
    }

    /// B01B1: `koala policy upgrade NAME [--yes]`: re-render from this koala's
    /// template (or a newer downloaded one: W15), show the change, and apply
    /// it only with --yes.
    func policyUpgrade() async throws -> Int32 {
        let name = command.arguments[0]
        let plan: PolicyUpgrade
        do {
            plan = try PolicyUpgrade.plan(stored: try await client.policy(name: name),
                                          templates: TemplateCatalog.current.policy.mapValues(\.template))
        } catch let error as PolicyError {
            say("koala: cannot upgrade \(TerminalText.escape(name)): \(TerminalText.escape(error.description))")
            return 1
        }
        switch plan {
        case .upToDate(let template, let version):
            if command.json { emit(jsonText(["name": name, "template": template, "version": version, "upToDate": true])) }
            else { say("policy \(TerminalText.escape(name)) is up to date (\(template) v\(version))") }
            return 0
        case .change(let template, let from, let to, let document, let diff):
            var applied = false
            if command.yes { _ = try await client.putPolicy(name: name, document: document); applied = true }
            if command.json {
                emit(jsonText(["name": name, "template": template, "from": from, "to": to, "upToDate": false,
                               "diff": diff, "applied": applied]))
                return 0
            }
            say(from == to ? "policy \(TerminalText.escape(name)) differs from \(template) v\(to) (edited after it was made); "
                    + "upgrading replaces those changes:"
                : "policy \(TerminalText.escape(name)): \(template) v\(from) -> v\(to):")
            for line in diff { emit(TerminalText.escape(line)) }
            say(applied ? "applied" : "run koala policy upgrade \(TerminalText.escape(name)) --yes to apply")
            return 0
        }
    }

    /// What a policy allows, in words; `--json` prints the stored document as is.
    func policyInspect() async throws -> Int32 {
        let name = command.arguments[0]
        let data = try await client.policy(name: name)
        guard !command.json, let policy = try? BrokerPolicy.parse(data) else {
            FileHandle.standardOutput.write(data)
            if data.last != 0x0a { emit("") }
            return 0
        }
        let listed = ((try await client.policies())["policies"] as? [[String: Any]] ?? [])
            .first { $0["name"] as? String == name }
        var state = (listed?["disabled"] as? Bool == true) ? "disabled" : "enabled"
        if let template = policy.template, let current = TemplateCatalog.current.policy[template.name]?.template,
           current.version > template.version {
            state += "; \(template.name) v\(current.version) is available: koala policy upgrade \(name)"
        }
        // B01A2b2: why the broker couldn't load it, when it is running.
        let reason = listed?["loaded"] as? Bool == false ? listed?["reason"] as? String : nil
        InspectRenderer.labeled(title: name, policy.describe()
                                + [(label: "state", lines: PolicyListing.inspectState(state, reason: reason))]).forEach(emit)
        return 0
    }

    func policyRemove() async throws -> Int32 {
        try await client.deletePolicy(name: command.arguments[0])
        say("removed policy \(TerminalText.escape(command.arguments[0]))")
        return 0
    }

    func policySetEnabled(_ enabled: Bool) async throws -> Int32 {
        let reply = try await client.setPolicy(name: command.arguments[0], enabled: enabled)
        if command.json { emit(jsonText(reply)); return 0 }
        let cancelled = reply["cancelled"] as? Int ?? 0
        say("policy \(TerminalText.escape(command.arguments[0])) \(enabled ? "enabled" : "disabled")"
            + (cancelled > 0 ? " (\(cancelled) in-flight requests cancelled)" : ""))
        return 0
    }

    func policyStatus() async throws -> Int32 {
        let reply = try await client.brokerStatus()
        if command.json { emit(jsonText(reply)); return 0 }
        guard reply["running"] as? Bool == true else { emit("koala-broker is not running"); return 0 }
        for run in reply["runs"] as? [[String: Any]] ?? [] {
            emit("vm \(TerminalText.escape("\(run["vm"] ?? "-")")) run \(TerminalText.escape("\(run["run"] ?? "-")"))")
            for grant in run["grants"] as? [[String: Any]] ?? [] {
                emit("  \(TerminalText.escape("\(grant["name"] ?? "-")")) (\(TerminalText.escape("\(grant["policy"] ?? "-")")))"
                     + " requests \(grant["requests"] ?? 0) refused \(grant["refused"] ?? 0) active \(grant["active"] ?? 0)")
            }
        }
        return 0
    }
}
