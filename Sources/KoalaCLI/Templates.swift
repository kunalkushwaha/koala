import KoalaSystem
import Foundation
import KoalaBroker
import KoalaClient
import KoalaConfiguration

// W14: agent VM templates. `koala template list|inspect`, and `koala create
// NAME --template T`, which renders the template locally, checks the
// manager, shows the whole plan, asks, and then makes the credentials,
// policies, volumes and VM, starts it and runs the setup in it. Nothing runs
// on the Mac: every step is an existing API call.

private struct TemplateFailure: Error { let message: String }

/// One rendered policy, ready to store.
private struct PlannedPolicy {
    let request: VMTemplate.PolicyRequest
    let document: Data
    let policy: BrokerPolicy
    let template: PolicyTemplate
    var reuse = false
}

extension Runner {
    /// T is a template's name (built in, or downloaded and newer: W15), or a
    /// file (it has a `/` or ends in `.json`). Returns the template and its
    /// source label.
    private func loadTemplate(_ reference: String) throws -> (template: VMTemplate, source: String) {
        if reference.contains("/") || reference.hasSuffix(".json") {
            let url = URL(fileURLWithPath: reference)
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) } catch {
                throw TemplateFailure(message: "cannot read \(reference)")
            }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: VMTemplate.maximumBytes + 1)) ?? Data()
            return (try VMTemplate.parse(data), "file")
        }
        guard let found = TemplateCatalog.current.vm[reference] else {
            throw TemplateFailure(message: "no template \(reference); see koala template list")
        }
        return (found.template, found.downloaded ? "downloaded" : "built-in")
    }

    private func renderPolicy(_ request: VMTemplate.PolicyRequest) throws -> PlannedPolicy {
        guard let template = TemplateCatalog.current.policy[request.template]?.template else {
            throw TemplateFailure(message: "policy \(request.name): no policy template \(request.template); "
                                  + "see koala policy templates")
        }
        // C27: a server on this computer takes no key, so a template's default
        // credential name isn't asked for.
        let local = PolicyTemplate.isLocalServer(request.origin ?? template.defaultOrigin)
        do {
            let document = try template.render(.init(
                name: request.name, credential: local ? nil : request.credential, origin: request.origin,
                tlsPin: request.tlsPin, groups: request.groups, models: request.models))
            return PlannedPolicy(request: request, document: document, policy: try BrokerPolicy.parse(document),
                                 template: template)
        } catch let error as PolicyError {
            throw TemplateFailure(message: "policy \(request.name): \(error.description)")
        }
    }

    // MARK: koala template list|inspect

    /// `koala template list [--json]`: the VM templates, then the policy
    /// templates (W16).
    func templateList() -> Int32 {
        let templates = TemplateCatalog.current.vm.values.sorted { $0.template.name < $1.template.name }
        let policies = TemplateCatalog.current.policy.values.sorted { $0.template.name < $1.template.name }
        if command.json {
            // W16: `templates` stays the VM templates; `policyTemplates` is added.
            emit(jsonText(["templates": templates.map { template, downloaded in
                ["name": template.name, "version": template.version, "description": template.description,
                 "source": downloaded ? "downloaded" : "built-in"]
            }, "policyTemplates": policies.map { Self.policyTemplateJSON($0.template, downloaded: $0.downloaded) }]))
            return 0
        }
        TemplateListing.templateList(
            vm: templates.map { .init(name: $0.template.name, version: $0.template.version, downloaded: $0.downloaded,
                                      description: $0.template.description) },
            policy: policies.map { Self.policyTemplateRow($0.template, downloaded: $0.downloaded) }).forEach(emit)
        return 0
    }

    /// `koala template inspect T|FILE [--set NAME=VALUE]... [--json]`: the
    /// parameters, and what `koala create` would make from it.
    func templateInspect() -> Int32 {
        let loaded: (template: VMTemplate, source: String)
        do { loaded = try loadTemplate(command.arguments[0]) } catch {
            return report(error, template: command.arguments[0])
        }
        let template = loaded.template
        if command.json { writeOutput(template.source); return 0 }
        // Rendered for a VM named after the template, as in its examples.
        let name = template.name.range(of: "^[a-z][a-z0-9-]{0,40}$", options: .regularExpression) != nil
            ? template.name : "agent"
        let unset = template.parameters.filter { parameter in
            parameter.defaultValue == nil && !command.settings.contains { $0.name == parameter.name }
        }
        var rendered: VMTemplate.Rendered?, policies: [PlannedPolicy] = []
        do {
            if unset.isEmpty {
                rendered = try template.render(vm: name, settings: command.settings.map { ($0.name, $0.value) },
                                               source: loaded.source)
                policies = try rendered!.policies.map(renderPolicy)
            }
        } catch {
            return report(error, template: template.name)
        }
        let origin = ["file": "from a file", "downloaded": "downloaded"][loaded.source] ?? "built in"
        CLIHelp.wrapLine("\(TerminalText.escape(template.name)) v\(template.version) (\(origin)): "
                         + TerminalText.escape(template.description), indent: 2).forEach(emit)
        if !template.parameters.isEmpty {
            emit("")
            emit("Parameters (set with --set NAME=VALUE):")
            let width = template.parameters.map(\.name.count).max() ?? 0
            for parameter in template.parameters {
                var line = "  " + parameter.name.padding(toLength: width + 2, withPad: " ", startingAt: 0)
                    + parameter.description
                switch parameter.defaultValue {
                case .string(let text)?:
                    line += text.isEmpty ? " (default: none)" : " (default: \(text.replacingOccurrences(of: "{{vm}}", with: "<VM>")))"
                case .integer(let number)?: line += " (default: \(number))"
                default: line += " (required)"
                }
                CLIHelp.wrapLine(TerminalText.escape(line), indent: width + 4).forEach(emit)
            }
        }
        guard let rendered else {
            emit("")
            emit("Set " + unset.map { "--set \($0.name)=..." }.joined(separator: " ") + " to see what it makes.")
            return 0
        }
        emit("")
        emit("koala create \(name) --template \(TerminalText.escape(command.arguments[0])) makes:")
        for line in planLines(name: name, rendered: rendered, policies: policies, credentials: [:], volumes: [:]) {
            emit(line)
        }
        if !rendered.notes.isEmpty {
            emit("")
            emit("Then it prints:")
            rendered.notes.forEach { emit("  " + TerminalText.escape($0)) }
        }
        return 0
    }

    /// Prints why a template can't be used; usage errors exit 2.
    private func report(_ error: Error, template: String) -> Int32 {
        switch error {
        case let failure as TemplateFailure:
            say("koala: template \(TerminalText.escape(template)): \(TerminalText.escape(failure.message))")
            return 1
        case let error as ConfigurationError where error.code == "INVALID_PARAMETER":
            say("koala: --set \(TerminalText.escape(error.pointer)): \(TerminalText.escape(error.message))")
            return 2
        case let error as ConfigurationError:
            say("koala: template \(TerminalText.escape(template)) at \(TerminalText.escape(error.pointer.isEmpty ? "/" : error.pointer)): "
                + TerminalText.escape(error.message))
            return 1
        default:
            say("koala: template \(TerminalText.escape(template)): \(TerminalText.escape("\(error)"))")
            return 1
        }
    }

    // MARK: The plan

    /// What the template makes, one line each. `credentials` and `volumes`
    /// say what happens to each (empty: not yet checked).
    private func planLines(name: String, rendered: VMTemplate.Rendered, policies: [PlannedPolicy],
                           credentials: [String: String], volumes: [String: Bool]) -> [String] {
        func text(_ value: Any?) -> String { TerminalText.escape("\(value ?? "-")") }
        let spec = (try? JSONSerialization.jsonObject(with: rendered.spec)) as? [String: Any] ?? [:]
        let image = spec["image"] as? [String: Any], resources = spec["resources"] as? [String: Any]
        var lines = ["  VM \(TerminalText.escape(name)): \(text(image?["reference"])), \(text(spec["profile"] ?? "lean")) "
                     + "\(text(spec["mode"]))"
                     + (resources.map { ", \(text($0["vcpus"])) CPU\(text($0["vcpus"]) == "1" ? "" : "s"), \(text($0["memoryMiB"])) MiB memory, "
                         + "\(text($0["diskMiB"])) MiB disk" } ?? "")]
        lines += FlagSpec.authorityLines(spec, templateInternet: rendered.templateInternet).map { "    " + $0 }
        for (credential, action) in credentials.sorted(by: { $0.key < $1.key }) {
            lines.append("  credential \(TerminalText.escape(credential)): \(action)")
        }
        for planned in policies {
            let models = planned.template.modelField.flatMap { planned.policy.fieldAllow[$0] }.map {
                ", models " + $0.sorted().joined(separator: ", ")
            } ?? ""
            let what = "\(planned.template.name) v\(planned.template.version), \(planned.policy.origin.text)\(models)"
                + (planned.policy.credentialName.map { ", key \($0)" } ?? ", no key")
            lines.append("  policy \(TerminalText.escape(planned.request.name)): "
                         + (planned.reuse ? "the stored one, which is the same (\(TerminalText.escape(what)))"
                                          : TerminalText.escape(what)))
        }
        // What the VM uses but the template doesn't make: the user's own
        // policies (their keys) and volumes (their data). A template file
        // could reach for these, so the plan names them.
        let made = Set(policies.map(\.request.name))
        let network = spec["network"] as? [String: Any]
        for case let grant as [String: Any] in network?["allow"] as? [Any] ?? []
            where grant["kind"] as? String == "broker" && !made.contains(grant["policy"] as? String ?? "") {
            lines.append("  policy \(text(grant["policy"])): yours, not made by this template "
                         + "(the VM can use its key)")
        }
        let madeVolumes = Set(rendered.volumes.map(\.name))
        for case let volume as [String: Any] in spec["volumes"] as? [Any] ?? []
            where !madeVolumes.contains(volume["name"] as? String ?? "") {
            lines.append("  volume \(text(volume["name"])): yours, not made by this template "
                         + "(the VM gets its data)")
        }
        for volume in rendered.volumes {
            let state = switch volumes[volume.name] {
            case true?: "the existing one, with its data"
            case false?: "\(volume.sizeMiB) MiB, new"
            case nil: "\(volume.sizeMiB) MiB"
            }
            lines.append("  volume \(TerminalText.escape(volume.name)): " + state)
        }
        if let setup = rendered.setup {
            if let ready = setup.ready {
                lines.append("  then waits, up to \(setup.readyTimeoutSeconds) s, until this succeeds in the VM: "
                             + TerminalText.escape(Self.shellLine(ready.arguments)))
            }
            for command in setup.commands {
                lines.append("  runs in the VM: " + TerminalText.escape(Self.shellLine(command.arguments))
                             + (command.user.map { " (as \(TerminalText.escape($0)))" } ?? ""))
            }
            if setup.restart { lines.append("  then restarts the VM") }
        }
        // C32: within 100 columns, each continuing two columns further in.
        // C32A: the VM line breaks between its parts; a command run in the
        // VM starts its own line, so it can be copied whole.
        return lines.enumerated().flatMap { index, line -> [String] in
            let indent = line.prefix { $0 == " " }.count + 2
            if index == 0 { return CLIHelp.wrapLine(line, indent: indent, between: ", ") }
            if line.count > OperationText.width, let marker = line.range(of: " in the VM: ") {
                let command = String(repeating: " ", count: indent) + line[marker.upperBound...]
                return [String(line[..<marker.lowerBound]) + " in the VM:"] + CLIHelp.wrapLine(command, indent: indent + 2)
            }
            return CLIHelp.wrapLine(line, indent: indent)
        }
    }

    /// Words as a shell would need them, for showing commands.
    static func shellLine(_ words: [String]) -> String {
        words.map { word in
            if !word.isEmpty, word.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0)
                || "-_./=:,@%+".unicodeScalars.contains($0)) }) {
                return word
            }
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    // MARK: koala create NAME --template T

    func createFromTemplate() async throws -> Int32 {
        let name = command.arguments[0], reference = command.template!
        // 1. Render, locally: bad input fails before the manager is asked.
        let template: VMTemplate, source: String, rendered: VMTemplate.Rendered
        var policies: [PlannedPolicy]
        do {
            (template, source) = try loadTemplate(reference)
            rendered = try template.render(vm: name, settings: command.settings.map { ($0.name, $0.value) },
                                           overrides: .init(vcpus: command.cpus, memoryMiB: command.memoryMiB,
                                                            diskMiB: command.diskMiB,
                                                            internet: command.internet ? true
                                                                : command.noInternet ? false : nil),
                                           source: source)
            policies = try rendered.policies.map(renderPolicy)
        } catch {
            return report(error, template: reference)
        }
        let spec = (try JSONSerialization.jsonObject(with: rendered.spec)) as? [String: Any] ?? [:]

        // 2. Check the manager. A refusal here changes nothing.
        func refuse(_ message: String) -> Int32 {
            say("koala: \(message); nothing was changed")
            return 1
        }
        if try await client.listVMs().contains(where: { $0["name"] as? String == name }) {
            return refuse("a VM named \(TerminalText.escape(name)) exists")
        }
        let stored = Set(((try await client.policies())["policies"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        for index in policies.indices where stored.contains(policies[index].request.name) {
            guard Self.canonical(try await client.policy(name: policies[index].request.name))
                    == Self.canonical(policies[index].document) else {
                return refuse("policy \(TerminalText.escape(policies[index].request.name)) exists and differs from the "
                              + "template's (see koala policy inspect \(TerminalText.escape(policies[index].request.name)))")
            }
            policies[index].reuse = true
        }
        let grants = ((spec["network"] as? [String: Any])?["allow"] as? [[String: Any]] ?? [])
            .filter { $0["kind"] as? String == "broker" }.compactMap { $0["policy"] as? String }
        for policy in grants where !stored.contains(policy) && !policies.contains(where: { $0.request.name == policy }) {
            return refuse("the VM's broker grant uses policy \(TerminalText.escape(policy)), which does not exist")
        }
        let existingVolumes = Set(((try await client.volumes())["items"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        let mounted = (spec["volumes"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        for volume in mounted where !existingVolumes.contains(volume) && !rendered.volumes.contains(where: { $0.name == volume }) {
            return refuse("the VM uses volume \(TerminalText.escape(volume)), which does not exist")
        }
        var credentials: [String: Bool] = [:]  // name → exists
        for planned in policies {
            for credential in planned.policy.credentialNames where credentials[credential] == nil {
                credentials[credential] = try await credentialExists(credential)
            }
        }
        let missing = credentials.filter { !$0.value }.keys.sorted()
        if command.valueStdin {
            guard credentials.count == 1 else {
                return refuse("--value-stdin sets one key, and this template uses \(credentials.count); "
                              + "set them first with koala credential set NAME")
            }
        } else if !missing.isEmpty, !Self.hasTerminal() {
            return refuse("no terminal to ask for the key of credential \(missing.joined(separator: ", ")); "
                          + "set it with koala credential set NAME, or use --value-stdin")
        }

        // 3. The plan.
        CLIHelp.wrapLine("Template \(TerminalText.escape(template.name)) v\(template.version) "
            + "(\(["file": "from the file \(TerminalText.escape(reference))", "downloaded": "downloaded"][source] ?? "built in")): "
            + TerminalText.escape(template.description), indent: 2).forEach(say)
        // C29: leave out empty values, and a credential no policy uses (a server
        // on this computer takes no key).
        let unused = Set(policies.filter { $0.policy.credentialNames.isEmpty }.compactMap(\.request.credential))
            .subtracting(policies.flatMap(\.policy.credentialNames))
        let parameters = template.parameters.compactMap { parameter -> String? in
            let value = rendered.values[parameter.name] ?? ""
            return value.isEmpty || unused.contains(value) ? nil : "\(parameter.name)=\(value)"
        }
        if !parameters.isEmpty {
            CLIHelp.wrapLine("Parameters: " + TerminalText.escape(parameters.joined(separator: " ")), indent: 2).forEach(say)
        }
        if source == "file" {
            say("This template is not one of koala's: check what the VM can reach before you continue.")
        }
        say("It will make:")
        let credentialActions = credentials.mapValues { exists -> String in
            command.valueStdin ? "set from stdin" + (exists ? ", replacing the stored key" : "")
                : exists ? "the stored key" : "koala asks for the key"
        }
        planLines(name: name, rendered: rendered, policies: policies, credentials: credentialActions,
                  volumes: Dictionary(uniqueKeysWithValues: rendered.volumes.map { ($0.name, existingVolumes.contains($0.name)) }))
            .forEach(say)
        say("  and leaves the VM running.")

        // 4. Confirm.
        if !command.yes {
            switch Self.confirm("Continue? [y/N] ") {
            case .yes: break
            case .no: say("koala: nothing was changed"); return interrupt.raised ? 130 : 1
            case .noTerminal: return refuse("no terminal to confirm on; add --yes to create without asking")
            }
        }

        // 5. Do it. Each step that succeeds is recorded for the report.
        var done: [String] = [], undo: [String] = []
        func fail(_ message: String, remaining: [String] = []) -> Int32 {
            if !message.isEmpty { say("koala: \(message)") }
            say("koala: stopped. Done so far: " + (done.isEmpty ? "nothing" : done.joined(separator: ", ")) + ".")
            if !remaining.isEmpty {
                say("To finish by hand:")
                remaining.forEach { say("  " + $0) }
            }
            if !undo.isEmpty {
                say("To remove what this run made:")
                undo.reversed().forEach { say("  " + $0) }
            }
            return interrupt.raised ? 130 : 1
        }
        let vm = TerminalText.escape(name)
        // An error after something was made is reported like a failed step.
        do {
            for credential in credentials.keys.sorted() where command.valueStdin || !(credentials[credential] ?? false) {
                guard var value = readValue(fromStdin: command.valueStdin, trimLine: false,
                                            prompt: "Key for credential \(credential): ") else {
                    return fail("")
                }
                defer { SecretInput.wipe(&value) }
                var body = Data(value)
                defer { body.resetBytes(in: 0..<body.count) }
                _ = try await client.setCredential(name: credential, value: body)
                done.append("credential \(credential) set")
                if !(credentials[credential] ?? false) { undo.append("koala credential rm \(credential)") }
            }
            for planned in policies where !planned.reuse {
                let reply = try await client.putPolicy(name: planned.request.name, document: planned.document)
                done.append("policy \(planned.request.name)")
                undo.append("koala policy rm \(planned.request.name)")
                if let error = reply["error"] as? String {
                    return fail("policy \(planned.request.name) was stored but not loaded: \(TerminalText.escape(error))")
                }
            }
            for volume in rendered.volumes where !existingVolumes.contains(volume.name) {
                say("creating volume \(volume.name)")
                guard try await perform("creating volume \(volume.name)", {
                    try await client.createVolume(name: volume.name, sizeMiB: volume.sizeMiB, idempotencyKey: $0)
                }) else { return fail("") }
                done.append("volume \(volume.name)")
                undo.append("koala volume rm \(volume.name)")
            }
            say("creating VM \(vm)")
            guard try await perform("creating VM \(vm)", { try await client.createVM(spec: rendered.spec, idempotencyKey: $0) }) else {
                return fail("")
            }
            done.append("VM \(vm)")
            undo.append("koala rm \(vm)")
            let id = try await resolve(name)
            let setup = rendered.setup
            let byHand = (setup?.commands ?? []).map { "koala exec \(vm) -- " + TerminalText.escape(Self.shellLine($0.arguments)) }
                + ((setup?.restart ?? false) ? ["koala stop \(vm) --wait", "koala start \(vm) --wait"] : [])
            say("starting VM \(vm) (the first start fetches the image)")
            guard try await perform("starting VM \(vm)", { try await client.lifecycle("start", id: id, idempotencyKey: $0) }) else {
                return fail("", remaining: ["koala start \(vm) --wait"] + byHand)
            }
            undo.append("koala stop \(vm) --wait")  // shown before koala rm: the list is printed in reverse
            done.append("VM \(vm) started")
            if let setup {
                guard try await waitUntilReady(id, setup) else { return fail("", remaining: byHand) }
                for (index, step) in setup.commands.enumerated() {
                    say("running in \(vm): " + TerminalText.escape(Self.shellLine(step.arguments)))
                    let code = try await runInVM(id, step, output: .standardError, timeout: 600)
                    guard code == 0 else {
                        return fail("the setup command exited \(code.map(String.init) ?? "with an unknown status")",
                                    remaining: Array(byHand.dropFirst(index)))
                    }
                }
                if !setup.commands.isEmpty { done.append("setup") }
                if setup.restart {
                    say("restarting VM \(vm)")
                    guard try await perform("stopping VM \(vm)", { try await client.lifecycle("stop", id: id, idempotencyKey: $0) }),
                          try await perform("starting VM \(vm)", { try await client.lifecycle("start", id: id, idempotencyKey: $0) }),
                          try await waitUntilReady(id, setup) else {
                        return fail("", remaining: ["koala start \(vm) --wait"])
                    }
                }
            }
        } catch let error as KoalaClientError {
            return fail(describe(error))
        } catch {
            return fail(TerminalText.escape("\(error)"))
        }

        // 6. Finish.
        emit("\(vm) is running (template \(TerminalText.escape(template.name)) v\(template.version))")
        rendered.notes.forEach { emit(TerminalText.escape($0)) }
        return 0
    }

    // MARK: Steps

    /// Submits one change and waits for its operation; false (after saying
    /// why) unless it succeeded. Each step waits up to --timeout (default
    /// 1800 s: a first start fetches the image).
    private func perform(_ what: String, _ submit: (String) async throws -> [String: Any]) async throws -> Bool {
        guard let receipt = try await submitOnce(submit), let operationID = receipt["operationId"] as? String else {
            say("koala: \(what): the outcome is unknown")
            return false
        }
        let seconds = command.hasTimeout ? command.timeoutSeconds : 1_800
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while true {
            if interrupt.raised {
                say("koala: stopped waiting; operation \(TerminalText.escape(operationID)) continues")
                return false
            }
            let operation: [String: Any]
            do { operation = try await client.operation(id: operationID) }
            catch let error as KoalaClientError where Self.transient(error) {
                guard Date() < deadline else { throw error }
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            switch operation["state"] as? String ?? "" {
            case "succeeded": return true
            case "failed", "cancelled":
                var line = "koala: \(what) failed"
                if let code = operation["errorCode"] as? String { line += ": \(TerminalText.escape(code))" }
                if let reason = (operation["result"] as? [String: Any])?["reason"] as? String {
                    line += ": \(TerminalText.escape(reason))"
                }
                say(line)
                return false
            default:
                guard Date() < deadline else {
                    say("koala: \(what): not finished after \(seconds) s; operation \(TerminalText.escape(operationID)) continues")
                    return false
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Runs a command in the running VM; its exit status, or nil when it
    /// could not run.
    private func runInVM(_ id: String, _ step: VMTemplate.Command, output: AttachLoop.OutputRoute,
                         timeout: Int) async throws -> Int32? {
        let (vm, _) = try await client.inspectVM(id: id)
        guard ["Running", "Degraded"].contains(vm["observedState"] as? String ?? ""),
              let runID = vm["currentRunId"] as? String else { return nil }
        var body: [String: Any] = ["runId": runID, "arguments": step.arguments, "terminal": false, "timeoutSeconds": timeout]
        if let user = step.user { body["user"] = user }
        guard let receipt = try await submitOnce({ try await client.createExecution(vmID: id, body: body, idempotencyKey: $0) }),
              let executionID = receipt["executionId"] as? String else { return nil }
        var loop = AttachLoop(client: client, executionID: executionID, runID: runID, write: true, interactive: false,
                              resultFile: nil, json: false, cursor: nil)
        loop.output = output
        loop.quiet = true
        return await loop.run()
    }

    /// Retries the template's readiness check every 2 s until it exits 0.
    private func waitUntilReady(_ id: String, _ setup: VMTemplate.Setup) async throws -> Bool {
        guard let ready = setup.ready else { return true }
        say("waiting until the VM is ready (up to \(setup.readyTimeoutSeconds) s)")
        let deadline = Date().addingTimeInterval(TimeInterval(setup.readyTimeoutSeconds))
        while !interrupt.raised {
            if (try? await runInVM(id, ready, output: .discard, timeout: 30)) == 0 { return true }
            guard Date() < deadline else {
                say("koala: the VM was not ready after \(setup.readyTimeoutSeconds) s: "
                    + TerminalText.escape(Self.shellLine(ready.arguments)) + " did not succeed")
                return false
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }

    // MARK: Terminal

    static func hasTerminal() -> Bool {
        let tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard tty >= 0 else { return false }
        close(tty)
        return true
    }

    enum Confirmation { case yes, no, noTerminal }

    /// Asks on the terminal, not stdin (which may carry a key).
    static func confirm(_ question: String) -> Confirmation {
        let tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard tty >= 0 else { return .noTerminal }
        defer { close(tty) }
        _ = question.withCString { LibC.write(tty, $0, strlen($0)) }
        var answer = [UInt8](), byte: UInt8 = 0
        // Polled, as the key prompt is, so Ctrl-C answers no at once.
        while answer.count < 16 {
            var poller = pollfd(fd: tty, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 100)
            if interrupt.raised { _ = "\n".withCString { LibC.write(tty, $0, 1) }; return .no }
            if ready <= 0 { continue }
            let count = LibC.read(tty, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 || byte == 0x0a { break }
            answer.append(byte)
        }
        let text = String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
        return text == "y" || text == "yes" ? .yes : .no
    }

    /// Equal policies are equal canonical JSON.
    static func canonical(_ document: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: document) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
