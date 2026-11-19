import KoalaSystem
import Foundation
import KoalaBroker
import KoalaClient
import KoalaConfiguration

// `koala`: the VM lifecycle CLI (W07B3A). Every VM mutation goes through the
// public API; exit codes: 0 success, 1 refused or failed, 2 usage,
// 3 outcome unknown, 130 interrupted wait.

/// Set by SIGINT; only local waiting reacts to it.
final class Interrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var raised: Bool { lock.withLock { value } }
    func raise() { lock.withLock { value = true } }
}

let interrupt = Interrupt()

func say(_ text: String) { writeError(Data((text + "\n").utf8)) }
func emit(_ text: String) { writeOutput(Data((text + "\n").utf8)) }

/// C39 (#415): every write to stdout and stderr. A reader that went away ends
/// koala at once and quietly with 141 (128 + SIGPIPE, as a shell reports a
/// process SIGPIPE ended); any other failure (a full disk) says so on stderr
/// and ends it with 1.
func writeOutput(_ data: Data) { finish(OutputWriter.write(data, to: STDOUT_FILENO)) }
func writeError(_ data: Data) { finish(OutputWriter.write(data, to: STDERR_FILENO)) }
private func finish(_ outcome: OutputWriter.Outcome) {
    switch outcome {
    case .written: return
    case .closed: exit(141)
    case .failed(let error):
        _ = OutputWriter.write(Data("koala: can't write the output: \(String(cString: strerror(error)))\n".utf8),
                               to: STDERR_FILENO)
        exit(1)
    }
}

func jsonText(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else {
        return "null"
    }
    return String(decoding: data, as: UTF8.self)
}

func describe(_ error: KoalaClientError) -> String {
    switch error {
    case .api(let status, let code, let message, _, let requestID, let details):
        var text = "error \(status) \(TerminalText.escape(code)): \(TerminalText.escape(message))"
        if let pointer = details["pointer"] { text += " at \(TerminalText.escape(pointer))" }
        if let requestID { text += " (request \(TerminalText.escape(requestID)))" }
        return text
    case .untrustedSocket(let reason): return "refusing the manager socket: \(TerminalText.escape(reason))"
    case .unavailable(let reason): return "manager unavailable: \(TerminalText.escape(reason))"
    case .uncertain(let reason): return "outcome unknown: \(TerminalText.escape(reason))"
    case .timeout: return "the manager did not answer in time"
    case .malformedResponse(let reason): return "malformed response: \(TerminalText.escape(reason))"
    case .responseTooLarge: return "response exceeds the client bound"
    }
}

/// C37 (#413): what to say instead of a bare 404 for a name whose create is
/// still running or just failed (MissingVMText).
struct MissingVMError: Error { let lines: [String] }

struct Runner {
    let command: ParsedCommand
    let client: KoalaClient

    func run() async -> Int32 {
        do {
            switch command.verb {
            case "list": return try await list()
            case "inspect": return try await inspect()
            case "create": return try await (command.template != nil ? createFromTemplate() : create())
            case "start", "stop": return try await lifecycle(command.verb)
            case "rm": return try await remove()
            case "edit": return try await edit()
            case "system-info": return await systemInfo()
            case "system-check": return systemCheck()
            case "system-start": return try await systemStart()
            case "system-stop": return try await systemStop()
            case "system-install": return await systemInstall()
            case "system-uninstall": return await systemUninstall()
            case "config-validate": return try configValidate()
            case "policy-validate": return try policyValidate()
            case "policy-add": return try await policyAdd()
            case "policy-list": return try await policyList()
            case "policy-inspect": return try await onePolicy(policyInspect)
            case "policy-rm": return try await onePolicy(policyRemove)
            case "policy-disable", "policy-enable": return try await onePolicy { try await policySetEnabled(command.verb == "policy-enable") }
            case "policy-status": return try await policyStatus()
            case "policy-check": return try await policyCheck()
            case "policy-test": return try await policyTest()
            case "policy-suggest": return try await onePolicy(policySuggest)
            case "policy-templates": return policyTemplates()
            case "policy-create": return try await policyCreate()
            case "policy-upgrade": return try await onePolicy(policyUpgrade)
            case "template-list": return templateList()
            case "template-inspect": return templateInspect()
            case "template-update": return await templateUpdate()
            case "image-list": return try await imageList()
            case "image-pull": return try await mutate(resource: nil) { key in
                try await client.pullImage(reference: command.arguments[0],
                                           registryLogin: command.registryLogin, idempotencyKey: key)
            }
            case "image-prune": return try await mutate(resource: nil) { key in
                try await client.pruneImages(idempotencyKey: key)
            }
            case "runtime-update": return try await runtimeUpdate()
            case "logs": return try await logs()
            case "events": return try await events()
            case "exec": return try await exec()
            case "run": return try await runJob()
            case "attach": return try await attach()
            case "execution-inspect": return try await executionInspect()
            case "operation-inspect": return try await operationInspect()
            // C32: a job cancelled before it started ends `cancelled`, which
            // is what was asked.
            case "execution-cancel": return try await executionCancel()
            case "volume-create": return try await mutate(resource: nil) { key in
                try await client.createVolume(name: command.arguments[0],
                                              sizeMiB: VolumeSize.parseMiB(command.size ?? "") ?? 0,
                                              idempotencyKey: key)
            }
            case "volume-list": return try await volumeList()
            case "volume-rm":
                let id = try await resolveVolume(command.arguments[0])
                return try await mutate(resource: nil) { key in try await client.deleteVolume(id: id, idempotencyKey: key) }
            case "console":
                // The read-only serial ring (W08B1), current-run-bound and escaped.
                var serial = command; serial.verb = "logs"; serial.serial = true; serial.execution = nil
                return try await Runner(command: serial, client: client).logs()
            case "stats": return try await stats()
            case "update": return try await update()
            case "cp": return try await copy()
            case "registry-login": return try await registryLogin()
            case "registry-logout": return try await registryLogout()
            case "secret-set": return try await secretSet()
            case "secret-inspect": return try await secretInspect()
            case "secret-rm": return try await secretRemove()
            case "credential-set": return try await credentialSet()
            case "credential-inspect": return try await credentialInspect()
            case "credential-rm": return try await credentialRemove()
            default: return 2
            }
        } catch let error as ServiceControlError {
            say("koala: \(TerminalText.escape(error.reason))")
            return 1
        } catch let error as MissingVMError {
            error.lines.forEach(say)
            return 1
        } catch let error as KoalaClientError {
            say("koala: \(describe(error))")
            return 1
        } catch let error as ConfigurationError {
            say("koala: invalid configuration at \(TerminalText.escape(error.pointer)): " +
                TerminalText.escape(error.message))
            return 1
        } catch let error as CLIUsageError {
            if case .invalid(let message) = error { say("koala: \(message)") }
            return 2
        } catch {
            say("koala: \(TerminalText.escape("\(error)"))")
            return 1
        }
    }

    func resolve(_ reference: String) async throws -> String {
        let vms = try await client.listVMs()
        let pairs = vms.compactMap { vm -> (id: String, name: String)? in
            guard let id = vm["id"] as? String, let name = vm["name"] as? String else { return nil }
            return (id, name)
        }
        switch NameResolution.resolve(reference, among: pairs) {
        case .resolved(let id): return id
        case .notFound:
            // C37 (#413): a name whose create is still running or just failed
            // says so; anything else (or an older manager) is the plain 404.
            if let latest = try? await client.recentCreates(name: reference).first,
               let lines = MissingVMText.lines(name: reference, latest: latest) {
                throw MissingVMError(lines: lines)
            }
            throw KoalaClientError.api(status: 404, code: "NOT_FOUND",
                                       message: "no VM has that ID or name", retryable: false,
                                       requestID: nil, details: [:])
        case .ambiguous(let ids):
            throw KoalaClientError.api(status: 409, code: "AMBIGUOUS_NAME",
                                       message: "several VMs have that name: " +
                                           ids.joined(separator: ", "),
                                       retryable: false, requestID: nil, details: [:])
        }
    }

    func list() async throws -> Int32 {
        let vms = try await client.listVMs()
        if command.json { emit(jsonText(["items": vms])); return 0 }
        emit("ID                                    NAME                 MODE         STATE              GEN")
        for vm in vms {
            func field(_ key: String) -> String { TerminalText.escape("\(vm[key] ?? "-")") }
            // Pads without truncating: escaped text is never cut mid-escape.
            func pad(_ text: String, _ width: Int) -> String {
                text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
            }
            emit([pad(field("id"), 37), pad(field("name"), 20), pad(field("mode"), 12),
                  pad(field("observedState"), 18), field("specGeneration")].joined(separator: " "))
        }
        return 0
    }

    // MARK: Volumes and stats (W09A2A)

    func volumeList() async throws -> Int32 {
        let page = try await client.volumes()
        if command.json { emit(jsonText(page)); return 0 }
        let items = page["items"] as? [[String: Any]] ?? []
        VolumeListing.table(items).forEach(emit)
        return 0
    }

    /// An ID wins; otherwise exactly one exact name must match.
    func resolveVolume(_ reference: String) async throws -> String {
        let items = (try await client.volumes()["items"] as? [[String: Any]] ?? []).compactMap { item -> (id: String, name: String)? in
            guard let id = item["id"] as? String, let name = item["name"] as? String else { return nil }
            return (id, name)
        }
        switch NameResolution.resolve(reference, among: items) {
        case .resolved(let id): return id
        case .notFound:
            throw KoalaClientError.api(status: 404, code: "NOT_FOUND", message: "no volume has that ID or name",
                                       retryable: false, requestID: nil, details: [:])
        case .ambiguous(let ids):
            throw KoalaClientError.api(status: 409, code: "AMBIGUOUS_NAME",
                                       message: "several volumes have that name: " + ids.joined(separator: ", "),
                                       retryable: false, requestID: nil, details: [:])
        }
    }

    /// `koala stats [VM] [--follow] [--json]` (W17): every running VM as a
    /// table, or one VM's details. The text takes two samples a second apart
    /// so the guest's CPU reads as a percentage; `--json` prints the API's
    /// samples as they are, one per line with `--follow`.
    func stats() async throws -> Int32 {
        var id: String?
        if let name = command.arguments.first { id = try await resolve(name) }
        func sample() async throws -> [String: Any] {
            if let id { return try await client.stats(vmID: id) }
            return try await client.allStats()
        }
        /// False when Ctrl-C arrived meanwhile.
        func pause(_ seconds: Double) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if interrupt.raised { return false }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return !interrupt.raised
        }
        if command.json {
            while true {
                emit(jsonText(try await sample()))
                if !command.follow { return 0 }
                guard await pause(Self.statsInterval) else { return 130 }
            }
        }
        var previous = try await sample()
        let live = id == nil ? !(previous["vms"] as? [Any] ?? []).isEmpty : previous["currentRunId"] is String
        if live { guard await pause(1) else { return 130 } }
        let terminal = isatty(STDOUT_FILENO) == 1
        while true {
            let current = live || command.follow ? try await sample() : previous
            let lines = id == nil ? StatsRenderer.table(previous: previous, current: current)
                : InspectRenderer.stats(current, previous: previous)
            if !command.follow { lines.forEach(emit); return 0 }
            if terminal { writeOutput(Data("\u{1b}[H\u{1b}[2J".utf8)) }
            lines.forEach(emit)
            if !terminal { emit("") }
            previous = current
            guard await pause(Self.statsInterval) else { return 130 }
        }
    }

    static let statsInterval = 2.0

    // MARK: Executions (W09A1)

    /// Submits once with one idempotency key, retrying only an uncertain
    /// outcome, like `mutate`. A refusal propagates (exit 1); an outcome that
    /// stays unknown is reported and returns nil (a lost start, exit 125).
    func submitOnce(_ submit: (String) async throws -> [String: Any]) async throws -> [String: Any]? {
        let key = UUID().uuidString.lowercased()
        var lastReason = ""
        for attempt in 1...3 {
            do { return try await submit(key) }
            catch KoalaClientError.uncertain(let reason) {
                lastReason = reason
                if attempt < 3 { try? await Task.sleep(for: .milliseconds(250 * attempt)) }
            }
        }
        say("koala: outcome unknown after 3 attempts (\(TerminalText.escape(lastReason))); idempotency key \(key)")
        return nil
    }

    /// Waits until an execution exists and has left `pending`, or until the
    /// deadline; a job's execution is visible before its VM has booted, and
    /// a not-yet-visible one (404) is treated as pending.
    private func waitForExecution(_ executionID: String, deadline: Date) async throws -> [String: Any]? {
        var cancelled = false
        while true {
            do {
                let view = try await client.execution(id: executionID)
                if view["state"] as? String != "pending" { return view }
            } catch KoalaClientError.api(status: 404, _, _, _, _, _) {}
            if interrupt.raised, !cancelled {
                cancelled = true
                say("koala: cancelling execution \(executionID)")
                _ = try? await client.cancelExecution(id: executionID, idempotencyKey: UUID().uuidString.lowercased())
            }
            guard Date() < deadline else { return nil }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// `koala exec [-it] [--user U] [--workdir DIR] [--env K=V]... [--timeout S]
    /// [--result-file PATH] VM -- ARGV...`
    func exec() async throws -> Int32 {
        let argv = Array(command.arguments.dropFirst())
        if command.terminal, isatty(0) != 1 || isatty(1) != 1 {
            say("koala: -t needs a terminal on stdin and stdout"); return 2
        }
        let id = try await resolve(command.arguments[0])
        let (vm, _) = try await client.inspectVM(id: id)
        // A Degraded VM (for example after a manager restart closed its
        // network session) still runs executions, as the API allows (W09B2).
        guard ["Running", "Degraded"].contains(vm["observedState"] as? String ?? ""),
              let runID = vm["currentRunId"] as? String else {
            say("koala: the VM is not running (\(TerminalText.escape("\(vm["observedState"] ?? "-")")))"); return 1
        }
        var body: [String: Any] = ["runId": runID, "arguments": argv, "terminal": command.terminal]
        if let user = command.user { body["user"] = user }
        if let workdir = command.workdir { body["workingDirectory"] = workdir }
        if !command.environment.isEmpty { body["environment"] = command.environment }
        if command.hasTimeout { body["timeoutSeconds"] = command.timeoutSeconds }
        guard let receipt = try await submitOnce({ try await client.createExecution(vmID: id, body: body, idempotencyKey: $0) }),
              let executionID = receipt["executionId"] as? String else { return ExecutionExit.uncertain }
        if ExecutionNotice.showsStart(stderrIsTerminal: isatty(2) == 1) {
            say("execution \(TerminalText.escape(executionID))")
        }
        return await AttachLoop(client: client, executionID: executionID, runID: runID, write: true,
                                interactive: command.interactive, resultFile: command.resultFile,
                                json: command.json, cursor: nil).run()
    }

    /// `koala run [--rm] [-it] --image REF [--profile P] [--cpus N] [--memory MiB]
    /// [--disk MiB] [--timeout S] [--detach] [--result-file PATH] -- ARGV...`
    func runJob() async throws -> Int32 {
        if command.terminal, isatty(0) != 1 || isatty(1) != 1 {
            say("koala: -t needs a terminal on stdin and stdout"); return 2
        }
        let image = command.image ?? ""
        var spec: [String: Any] = [
            "name": "run-\(UUID().uuidString.prefix(8).lowercased())", "mode": "job",
            "image": image.hasPrefix("catalog:")
                ? ["kind": "catalog", "reference": String(image.dropFirst(8)), "platform": HostPlatform.guest]
                : ["kind": "oci", "reference": image, "platform": HostPlatform.guest],
            "resources": ["vcpus": command.cpus ?? 1, "memoryMiB": command.memoryMiB ?? 512,
                          "diskMiB": command.diskMiB ?? 1024],
        ]
        if let profile = command.profile { spec["profile"] = profile }
        var process: [String: Any] = ["arguments": command.arguments, "terminal": command.terminal]
        if command.hasTimeout { process["timeoutSeconds"] = command.timeoutSeconds }
        spec["process"] = process
        let data = try JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let receipt = try await submitOnce({ try await client.submitJob(spec: data, idempotencyKey: $0) }),
              let executionID = receipt["executionId"] as? String, let runID = receipt["runId"] as? String,
              let vmID = receipt["vmId"] as? String else { return ExecutionExit.uncertain }
        if ExecutionNotice.showsStart(stderrIsTerminal: isatty(2) == 1) {
            say("accepted job \(TerminalText.escape("\(receipt["operationId"] ?? "")")) vm \(TerminalText.escape(vmID)) " +
                "execution \(TerminalText.escape(executionID))")
        } else if command.detach {
            say(ExecutionNotice.detached(executionID: TerminalText.escape(executionID)))
        }
        if command.detach {
            if command.json { emit(jsonText(receipt)) }
            return 0
        }
        // The job's VM boots first; attach once the execution has started.
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds + 300))
        guard let view = try await waitForExecution(executionID, deadline: deadline) else {
            say("koala: the job did not start in time; execution \(executionID)"); return ExecutionExit.uncertain
        }
        // C33: a job that ended before its command started (its VM didn't
        // boot, the image doesn't fit, …) has nothing to attach to.
        if ["failed", "cancelled"].contains(view["state"] as? String ?? ""),
           let operationID = receipt["operationId"] as? String,
           let job = try? await client.operation(id: operationID),
           ["failed", "cancelled"].contains(job["state"] as? String ?? ""),
           (job["result"] as? [String: Any])?["executionState"] as? String == nil {
            JobText.notStarted(code: job["errorCode"] as? String).forEach(say)
            return 1
        }
        if ["completed", "failed"].contains(view["state"] as? String ?? "") {
            return await AttachLoop(client: client, executionID: executionID, runID: runID, write: false,
                                    interactive: false, resultFile: command.resultFile, json: command.json,
                                    cursor: nil).run()
        }
        return await AttachLoop(client: client, executionID: executionID, runID: runID, write: true,
                                interactive: command.interactive, resultFile: command.resultFile,
                                json: command.json, cursor: nil).run()
    }

    /// `koala attach [--no-stdin] [--cursor N] [--result-file PATH] EXECUTION`
    func attach() async throws -> Int32 {
        let executionID = command.arguments[0]
        guard let view = try await waitForExecution(
            executionID, deadline: Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))) else {
            say("koala: execution \(TerminalText.escape(executionID)) did not start in time"); return ExecutionExit.uncertain
        }
        guard let runID = view["runId"] as? String else { say("koala: the execution has no run"); return 1 }
        return await AttachLoop(client: client, executionID: executionID, runID: runID, write: !command.noStdin,
                                interactive: !command.noStdin, resultFile: command.resultFile,
                                json: command.json, cursor: command.cursor).run()
    }

    /// `koala execution inspect [--json] EXECUTION`
    func executionInspect() async throws -> Int32 {
        let view = try await client.execution(id: command.arguments[0])
        if command.json { emit(jsonText(view)); return 0 }
        InspectRenderer.execution(view).forEach(emit)
        return 0
    }

    /// C37 (#412): `koala operation inspect [--wait] [--json] OPERATION`.
    func operationInspect() async throws -> Int32 {
        let id = command.arguments[0]
        let view: [String: Any]
        do { view = try await client.operation(id: id) }
        catch KoalaClientError.api(404, _, _, _, _, _) {
            say("koala: no operation has the ID \(TerminalText.escape(id))"); return 1
        }
        if command.wait { return try await waitForOperation(id, receipt: view, done: ["succeeded"]) }
        if command.json { emit(jsonText(view)); return 0 }
        let state = view["state"] as? String ?? ""
        guard ["succeeded", "failed", "cancelled"].contains(state) else {
            let kind = view["kind"] as? String ?? ""
            emit("\(TerminalText.escape(state)) \(TerminalText.escape(id))" + (kind.isEmpty ? "" : " (\(TerminalText.escape(kind)))"))
            return 0
        }
        Self.finishedLines(view, id: id).forEach(emit)
        return state == "succeeded" ? 0 : 1
    }

    /// The finished line `--wait` prints; W10B: a failed operation can say why.
    static func finishedLines(_ operation: [String: Any], id: String) -> [String] {
        let state = operation["state"] as? String ?? ""
        let reason = state == "failed" ? (operation["result"] as? [String: Any])?["reason"] as? String : nil
        return OperationText.finished(state: state, id: id, code: operation["errorCode"] as? String, reason: reason)
    }

    /// `koala events [--vm VM] [--follow] [--json]`: SSE audit events.
    func events() async throws -> Int32 {
        var query: [String: String] = [:]
        if let vm = command.vm { query["vmId"] = try await resolve(vm) }
        if !command.follow { query["follow"] = "false" }
        for try await block in client.followEvents(query: query) {
            if interrupt.raised { return 130 }
            guard let (name, data) = EventRenderer.parse(block) else { continue }
            if command.json {
                emit(jsonText(name == "event-gap" ? ["event": name, "data": data] : data))
                continue
            }
            // C37 (#413): a failed create's event names the VM it was for,
            // read from its operation (events themselves hold no names).
            var shown = data
            if name == "operation.failed", data["transition"] as? String == "vm.create",
               let id = data["operationId"] as? String,
               let result = (try? await client.operation(id: id))?["result"] as? [String: Any],
               let vmName = result["name"] as? String {
                shown["vmName"] = vmName
            }
            let (out, err) = EventRenderer.render(name: name, data: shown)
            if !out.isEmpty { writeOutput(Data(out.utf8)) }
            if !err.isEmpty { writeError(Data(err.utf8)) }
        }
        return 0
    }

    /// `koala logs VM (--execution ID | --serial) [--run ID] [--follow] [--json]`.
    /// JSON goes to stdout unchanged; human output is escaped (LogRenderer).
    func logs() async throws -> Int32 {
        let id: String
        do {
            id = try await resolve(command.arguments[0])
        } catch KoalaClientError.api(status: 404, _, _, _, _, _)
            where command.run != nil && LogTarget.isVMID(command.arguments[0]) {
            // A deleted disposable VM keeps its retained logs (W08C); only
            // its ID with an explicit run can name them.
            id = command.arguments[0]
        }
        var runID = command.run
        var execution = command.execution
        if runID == nil {
            let vm = try await client.inspectVM(id: id).vm
            runID = vm["currentRunId"] as? String
            // Neither --execution nor --serial: the current run's primary process (W09B2).
            if execution == nil, !command.serial, runID != nil {
                guard let primary = vm["primaryExecutionId"] as? String else {
                    VMText.noMainCommand(vm: vm["name"] as? String ?? command.arguments[0]).forEach(say)
                    return 1
                }
                execution = primary
            }
        }
        guard let runID else {
            say("koala: the VM has no current run; pass --run ID")
            return 1
        }
        var query = ["runId": runID]
        if let execution { query["executionId"] = execution } else { query["source"] = "serial" }
        func show(_ object: [String: Any]) {
            if command.json { emit(jsonText(object)); return }
            let (out, err) = LogRenderer.render(object)
            if !out.isEmpty { writeOutput(Data(out.utf8)) }
            if !err.isEmpty { writeError(Data(err.utf8)) }
        }
        if command.follow {
            for try await data in client.followLogs(vmID: id, query: query) {
                if interrupt.raised { return 130 }
                guard let line = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                switch line["type"] as? String {
                case "heartbeat": if command.json { emit(jsonText(line)) }
                case "end":
                    if command.json { emit(jsonText(line)) }
                    return line["reason"] as? String == "complete" ? 0 : 1
                default: show(line)
                }
            }
            return 0
        }
        // An ended execution's output may still be reaching the spool: wait
        // for `complete` (bounded, as attach does) instead of stopping at an
        // empty page and printing nothing (S01C3).
        let deadline = Date().addingTimeInterval(30)
        var ended: Bool?
        while true {
            let page = try await client.logsPage(vmID: id, query: query)
            let entries = page["entries"] as? [[String: Any]] ?? []
            if command.json { emit(jsonText(page)) } else { entries.forEach(show) }
            let cursor = page["cursor"] as? String
            if let cursor { query["cursor"] = cursor }
            let complete = page["complete"] as? Bool == true
            if !complete, entries.isEmpty, ended == nil, let executionID = query["executionId"] {
                let state = (try? await client.execution(id: executionID))?["state"] as? String
                ended = state == "completed" || state == "failed"
            }
            switch LogsPaging.after(
                entries: entries.count, cursor: cursor != nil, complete: complete,
                executionEnded: ended ?? false, waitExpired: Date() >= deadline) {
            case .next: continue
            case .wait: try await Task.sleep(for: .milliseconds(200))
            case .done: return 0
            case .incomplete:
                writeError(Data("koala: retained output may be incomplete\n".utf8))
                return 1
            }
        }
    }

    func inspect() async throws -> Int32 {
        let id = try await resolve(command.arguments[0])
        let (vm, _) = try await client.inspectVM(id: id)
        if command.export {
            // The stored spec is already resolved (image digest, profile,
            // resources, runtime); export wraps and validates it locally.
            guard let spec = vm["spec"] else { throw CLIUsageError.invalid("the VM has no spec") }
            let document: [String: Any] = [
                "apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": spec,
            ]
            let data = try JSONSerialization.data(
                withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
            _ = try ConfigurationParser.validate(data)
            emit(String(decoding: data, as: UTF8.self))
            return 0
        }
        if command.json { emit(jsonText(vm)); return 0 }
        InspectRenderer.vm(vm).forEach(emit)
        return 0
    }

    func create() async throws -> Int32 {
        let spec: Any
        if let path = command.file {
            let data = path == "-"
                ? FileHandle.standardInput.readDataToEndOfFile()
                : try Data(contentsOf: URL(fileURLWithPath: path))
            _ = try ConfigurationParser.validate(data)
            guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let fileSpec = document["spec"] as? [String: Any] else {
                throw CLIUsageError.invalid("the file has no VM spec")
            }
            // A file's authority is shown as the flags' is (W09B2).
            for line in FlagSpec.authorityLines(fileSpec) { say(line) }
            spec = fileSpec
        } else {
            var rendered = try FlagSpec.make(command)
            // A --mount host path is canonicalized here, on the host that owns
            // it (share grants require canonical roots); the authority line
            // shows what will actually be granted.
            if let shares = rendered["shares"] as? [[String: Any]] {
                rendered["shares"] = try shares.map { share -> [String: Any] in
                    var share = share
                    guard let source = share["source"] as? String, let resolved = realpath(source, nil) else {
                        throw CLIUsageError.invalid("--mount host path does not exist: \(share["source"] ?? "")")
                    }
                    defer { free(resolved) }
                    share["source"] = String(cString: resolved)
                    return share
                }
            }
            // What the spec asks the host for, before anything is submitted.
            for line in FlagSpec.authorityLines(rendered) { say(line) }
            spec = rendered
        }
        let canonical = try ConfigurationParser.validateVMSpec(
            JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])).canonicalData
        if let refusal = await grantConflict(spec, created: true) { say(refusal); return 1 }
        return try await mutate(resource: nil) { key in
            try await client.createVM(spec: canonical, idempotencyKey: key)
        }
    }

    /// C34 (#366): two broker grants whose policies set the same guest
    /// variable; the broker refuses such a start, and this says so first.
    /// A policy that can't be read is left to the start to report.
    func grantConflict(_ spec: Any, created: Bool) async -> String? {
        let network = (spec as? [String: Any])?["network"] as? [String: Any]
        var grants: [(grant: String, variables: Set<String>)] = []
        for case let grant as [String: Any] in network?["allow"] as? [Any] ?? [] where grant["kind"] as? String == "broker" {
            guard let name = grant["name"] as? String, let policyName = grant["policy"] as? String,
                  let document = try? await client.policy(name: policyName),
                  let policy = try? BrokerPolicy.parse(document) else { continue }
            grants.append((name, Set(policy.guestEnvironment(grant: name).keys)))
        }
        guard let clash = BrokerPolicy.environmentConflict(grants) else { return nil }
        return CLIHelp.wrapLine("koala: " + TerminalText.escape(BrokerPolicy.conflictReason(
            variable: clash.variable, first: clash.first, second: clash.second))
            + "; nothing was \(created ? "created" : "changed")", indent: 2).joined(separator: "\n")
    }

    func lifecycle(_ action: String) async throws -> Int32 {
        let reference = command.arguments[0]
        let id = try await resolve(reference)
        if action == "stop", let refusal = try await jobOwned(id: id, reference: reference) {
            refusal.forEach(say); return 1
        }
        do {
            return try await mutate(resource: id) { key in
                try await client.lifecycle(action, id: id, idempotencyKey: key)
            }
        } catch let error as KoalaClientError {
            // #501: a VM the manager won't stop now gets what it is doing and
            // what to run, not a bare 409. `--json` keeps the API's error.
            guard action == "stop", !command.json, case .api(409, "INVALID_STATE", _, _, _, _) = error,
                  let vm = try? await client.inspectVM(id: id).vm,
                  let state = vm["observedState"] as? String else { throw error }
            let name = vm["name"] as? String ?? reference
            if state == "Stopping", command.wait { return try await waitForStopUnderWay(id: id, name: name) }
            guard let refusal = VMText.notStoppable(vm: name, state: state) else { throw error }
            refusal.forEach(say)
            return state == "Stopping" ? 0 : 1
        }
    }

    /// #501: `koala stop VM --wait` of a VM that is already stopping waits for
    /// that stop, as the user asked to wait for a stop, until `--timeout`.
    func waitForStopUnderWay(id: String, name: String) async throws -> Int32 {
        say(VMText.waitingForStop(vm: name))
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        while !interrupt.raised {
            var state: String?
            do { state = try await client.inspectVM(id: id).vm["observedState"] as? String }
            catch KoalaClientError.api(404, _, _, _, _, _) { state = "" }  // removed once stopped
            catch {}  // a manager restart: ask again until the deadline
            if let state, state != "Stopping" {
                let ended = VMText.stopUnderWayEnded(vm: name, state: state)
                (ended.status == 0 ? emit : say)(ended.lines.joined(separator: "\n"))
                return ended.status
            }
            guard Date() < deadline else {
                say("koala: \(TerminalText.escape(name)) is still stopping after \(command.timeoutSeconds)s; see koala list")
                return 3
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        say("koala: stopped waiting; \(TerminalText.escape(name))'s stop continues")
        return 130
    }

    /// `koala update VM -f FILE [--wait]`: replaces a stopped VM's spec
    /// (`PUT /v1/vms/{id}/spec`), bound by `If-Match` to the generation just
    /// read. The usual flow is `inspect --export`, edit, `update` (W09B2).
    func update() async throws -> Int32 {
        let path = command.file ?? "-"
        let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: path))
        _ = try ConfigurationParser.validate(data)
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let spec = document["spec"] as? [String: Any] else {
            throw CLIUsageError.invalid("the file has no VM spec")
        }
        let id = try await resolve(command.arguments[0])
        let (_, etag) = try await client.inspectVM(id: id)
        // What the new spec asks the host for, before anything is submitted.
        for line in FlagSpec.authorityLines(spec) { say(line) }
        if let refusal = await grantConflict(spec, created: false) { say(refusal); return 1 }
        let body = try JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys, .withoutEscapingSlashes])
        return try await mutate(resource: id) { key in
            try await client.replaceSpec(id: id, spec: body, ifMatch: etag, idempotencyKey: key)
        }
    }

    /// W11: `koala edit VM [--wait]`. The exported spec opens in the user's
    /// editor; a valid change is applied with the ETag read before editing,
    /// and the file is kept whenever the change is not applied.
    func edit() async throws -> Int32 {
        let reference = command.arguments[0]
        let id = try await resolve(reference)
        let (vm, etag) = try await client.inspectVM(id: id)
        let state = vm["observedState"] as? String ?? "-"
        guard state == "Stopped" else {
            say("koala: \(TerminalText.escape(reference)) is \(TerminalText.escape(state)); stop it first: "
                + "koala stop \(TerminalText.escape(reference)) --wait")
            return 1
        }
        guard let spec = vm["spec"] else { throw CLIUsageError.invalid("the VM has no spec") }
        let original = try SpecEditor.document(spec: spec)
        let path = try SpecEditor.write(original, name: vm["name"] as? String ?? "vm")
        let words = SpecEditor.editorCommand(environment: ProcessInfo.processInfo.environment)
        let editor = Process()
        editor.executableURL = URL(fileURLWithPath: words[0])
        editor.arguments = Array(words.dropFirst()) + [path]
        try editor.run()
        editor.waitUntilExit()
        let kept = "the edit is kept in \(TerminalText.escape(path)); to apply it later: "
            + "koala update \(TerminalText.escape(reference)) -f \(TerminalText.escape(path)) --wait"
        guard editor.terminationStatus == 0 else {
            say("koala: the editor exited \(editor.terminationStatus); nothing changed")
            say(kept)
            return 1
        }
        switch SpecEditor.evaluate(original: original, path: path, canonicalSpec: Self.canonicalSpec) {
        case .unchanged:
            SpecEditor.remove(path)
            say("no change")
            return 0
        case .invalid(let reason):
            say("koala: invalid: \(TerminalText.escape(reason))")
            say(kept)
            return 1
        case .changed(let canonical):
            if let object = try? JSONSerialization.jsonObject(with: canonical) as? [String: Any] {
                for line in FlagSpec.authorityLines(object) { say(line) }
            }
            do {
                let code = try await mutate(resource: id) { key in
                    try await client.replaceSpec(id: id, spec: canonical, ifMatch: etag, idempotencyKey: key)
                }
                if code == 0 { SpecEditor.remove(path) } else { say(kept) }
                return code
            } catch {
                say(kept)
                throw error
            }
        }
    }

    /// A whole VM document validated, and its spec in canonical form.
    static func canonicalSpec(_ document: Data) throws -> Data {
        _ = try ConfigurationParser.validate(document)
        guard let object = try JSONSerialization.jsonObject(with: document) as? [String: Any], let spec = object["spec"] else {
            throw CLIUsageError.invalid("the file has no VM spec")
        }
        return try ConfigurationParser.validateVMSpec(
            JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])).canonicalData
    }

    func remove() async throws -> Int32 {
        let id = try await resolve(command.arguments[0])
        if let refusal = try await jobOwned(id: id, reference: command.arguments[0]) {
            refusal.forEach(say); return 1
        }
        // The removal is bound to the generation just resolved.
        let (vm, etag) = try await client.inspectVM(id: id)
        let name = vm["name"] as? String ?? command.arguments[0]
        // C62 (#496): a VM the manager won't remove gets what to do, not a bare 409.
        if let refusal = VMText.notRemovable(vm: name, state: vm["observedState"] as? String ?? "") {
            refusal.forEach(say); return 1
        }
        do {
            return try await mutate(resource: id) { _ in
                try await client.removeVM(id: id, ifMatch: etag)
            }
        } catch let error as KoalaClientError {
            // Its state changed since it was read: say what it is now.
            guard case .api(409, "INVALID_STATE", _, _, _, _) = error,
                  let now = (try? await client.inspectVM(id: id).vm)?["observedState"] as? String,
                  let refusal = VMText.notRemovable(vm: name, state: now) else { throw error }
            refusal.forEach(say); return 1
        }
    }

    /// `koala execution cancel ID [--wait]`. C32: a job cancelled before it
    /// started ends `cancelled`, which is what was asked; and with `--wait`,
    /// a job's command is done when its VM is gone, as the job removes it.
    func executionCancel() async throws -> Int32 {
        let id = command.arguments[0]
        let vmID = (try? await client.execution(id: id))?["vmId"] as? String
        let status = try await mutate(resource: nil, done: ["succeeded", "cancelled"]) { key in
            try await client.cancelExecution(id: id, idempotencyKey: key)
        }
        guard status == 0, command.wait, let vmID,
              (try? await client.inspectVM(id: vmID).vm)?["mode"] as? String == "job" else { return status }
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        while Date() < deadline, !interrupt.raised {
            do { _ = try await client.inspectVM(id: vmID) }
            catch KoalaClientError.api(404, _, _, _, _, _) { return 0 }
            catch {}  // a manager restart: ask again until the deadline
            try? await Task.sleep(for: .milliseconds(250))
        }
        say("koala: the job's VM is still being removed; see koala list")
        return 3
    }

    /// C32: a running job's VM belongs to its job, which the manager refuses
    /// to stop or remove (409); say so, with the command that ends it.
    func jobOwned(id: String, reference: String) async throws -> [String]? {
        let vm = try await client.inspectVM(id: id).vm
        guard vm["mode"] as? String == "job", vm["currentRunId"] != nil else { return nil }
        return VMText.jobOwned(vm: vm["name"] as? String ?? reference,
                               execution: vm["primaryExecutionId"] as? String)
    }

    // MARK: System control (the verified installed job only)

    func reachable() async -> [String: Any]? { try? await client.system() }

    func systemInfo() async -> Int32 {
        var report: [String: Any] = [:]
        report["installation"] = ServiceInstallationReport.make { try KoalaServiceController().verify() }
        let manager = await reachable()
        report["manager"] = manager ?? NSNull()
        // W18: what new VMs would get now; an older manager has no status (404).
        report["status"] = manager == nil ? NSNull() : ((try? await client.systemStatus()) ?? NSNull())
        report["cli"] = ["version": installedVersion()]
        if command.json { emit(jsonText(report)); return 0 }
        InspectRenderer.systemInfo(report).forEach(emit)
        return 0
    }

    func systemStart() async throws -> Int32 {
        if await reachable() != nil { emit("manager already running"); return 0 }
        try KoalaServiceController().kickstart()
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        while Date() < deadline {
            if await reachable() != nil { emit("manager running"); return 0 }
            try? await Task.sleep(for: .milliseconds(250))
        }
        say("koala: the manager did not answer within \(command.timeoutSeconds)s")
        return 3
    }

    func systemStop() async throws -> Int32 {
        guard await reachable() != nil else {
            _ = try KoalaServiceController().verify()
            emit("manager not running"); return 0
        }
        let live = VMLiveness.live(try await client.listVMs())
        if !live.isEmpty {
            let names = live.map { TerminalText.escape("\($0["name"] ?? "")") }.joined(separator: ", ")
            guard command.stopVMs else {
                say("koala: refusing to stop the manager with live VMs: \(names); use --stop-vms")
                return 1
            }
            for vm in live {
                guard let id = vm["id"] as? String else { continue }
                // Already on its way down (a finished job is removed asynchronously).
                if vm["observedState"] as? String == "Stopping" { continue }
                var waiting = command; waiting.wait = true; waiting.json = false
                let stopped: Int32
                do {
                    stopped = try await Runner(command: waiting, client: client)
                        .mutate(resource: id) { key in try await client.lifecycle("stop", id: id, idempotencyKey: key) }
                } catch let KoalaClientError.api(status, code, _, _, _, _)
                            where (status == 409 && code == "INVALID_STATE") || (status == 404 && code == "NOT_FOUND") {
                    stopped = 0  // stopping or removed since the listing; the wait below decides
                }
                guard stopped == 0 else {
                    say("koala: VM \(TerminalText.escape(id)) did not stop; the manager keeps running")
                    return 1
                }
            }
            // Wait until no VM is live, so no worker is left behind the manager.
            let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
            while true {
                let still = VMLiveness.live(try await client.listVMs())
                if still.isEmpty { break }
                guard Date() < deadline else {
                    let names = still.map { TerminalText.escape("\($0["name"] ?? "")") }.joined(separator: ", ")
                    say("koala: VMs still stopping after \(command.timeoutSeconds)s: \(names); the manager keeps running")
                    return 1
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        try KoalaServiceController().terminate()
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        while Date() < deadline {
            if await reachable() == nil { emit("manager stopped"); return 0 }
            try? await Task.sleep(for: .milliseconds(250))
        }
        say("koala: the manager still answers after \(command.timeoutSeconds)s")
        return 3
    }

    // MARK: Configuration, images and runtime

    func configValidate() throws -> Int32 {
        let path = command.file!
        let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: path))
        let validated = try ConfigurationParser.validate(data)
        let kind: String
        switch validated.document {
        case .virtualMachine: kind = "VirtualMachine"
        default: kind = "configuration"
        }
        if command.json { emit(jsonText(["valid": true, "kind": kind])) } else { emit("valid \(kind)") }
        return 0
    }

    func imageList() async throws -> Int32 {
        let images = try await client.listImages()
        if command.json { emit(jsonText(images)); return 0 }
        let items = (images as? [String: Any])?["items"] as? [[String: Any]] ?? (images as? [[String: Any]] ?? [])
        for item in items {
            emit(["reference", "manifestDigest", "platform"].map {
                TerminalText.escape("\(item[$0] ?? "-")") }.joined(separator: "  "))
        }
        return 0
    }

    func runtimeUpdate() async throws -> Int32 {
        let id = try await resolve(command.arguments[0])
        let (_, etag) = try await client.inspectVM(id: id)
        return try await mutate(resource: id) { key in
            try await client.runtimeUpdate(id: id, bundle: command.bundle!, rollback: command.rollback,
                                           ifMatch: etag, idempotencyKey: key)
        }
    }

    static func transient(_ error: KoalaClientError) -> Bool {
        switch error {
        case .unavailable, .uncertain, .timeout: return true
        default: return false
        }
    }

    /// One idempotency key for all attempts. An uncertain outcome is retried
    /// with the same key, never resubmitted under a new one.
    func mutate(resource: String?, done: Set<String> = ["succeeded"],
                _ submit: (String) async throws -> [String: Any]) async throws -> Int32 {
        let key = UUID().uuidString.lowercased()
        var receipt: [String: Any]?
        var lastReason = ""
        for attempt in 1...3 {
            do { receipt = try await submit(key); break }
            catch KoalaClientError.uncertain(let reason) {
                lastReason = reason
                if attempt < 3 { try? await Task.sleep(for: .milliseconds(250 * attempt)) }
            }
        }
        guard let receipt, let operationID = receipt["operationId"] as? String else {
            say("koala: outcome unknown after 3 attempts (\(TerminalText.escape(lastReason))); " +
                "idempotency key \(key)")
            if let resource { say("koala: check with: koala inspect \(resource)") }
            if command.json { emit(jsonText(["outcome": "unknown", "idempotencyKey": key])) }
            return 3
        }
        if !command.json {
            let kind = receipt["kind"] as? String ?? ""
            say("accepted operation \(TerminalText.escape(operationID))" + (kind.isEmpty ? "" : " (\(TerminalText.escape(kind)))"))
        }
        guard command.wait else {
            if command.json { emit(jsonText(receipt)) }
            else {
                let state = receipt["state"] as? String ?? ""
                emit("\(TerminalText.escape(state)) \(TerminalText.escape(operationID))")
                // C37 (#412): where to see how it ends.
                if ["pending", "running"].contains(state) {
                    emit("  Follow it: koala operation inspect \(TerminalText.escape(operationID)) --wait")
                }
            }
            return receipt["state"] as? String == "failed" ? 1 : 0
        }
        return try await waitForOperation(operationID, receipt: receipt, done: done)
    }

    /// Polls an operation until it finishes or `--timeout` passes (C37: shared
    /// by every mutating command and `operation inspect --wait`).
    func waitForOperation(_ operationID: String, receipt: [String: Any], done: Set<String>) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        var delay = OperationWait.first
        let began = Date()
        while true {
            if interrupt.raised {
                say("koala: stopped waiting; operation \(TerminalText.escape(operationID)) continues")
                if command.json { emit(jsonText(receipt)) }
                return 130
            }
            // A manager restart or transport loss does not end the wait: the
            // same operation is polled again until the deadline.
            let operation: [String: Any]
            do { operation = try await client.operation(id: operationID) }
            catch let error as KoalaClientError where Self.transient(error) {
                guard Date() < deadline else { throw error }
                if !command.json { say("koala: manager unreachable; still waiting for \(TerminalText.escape(operationID))") }
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let state = operation["state"] as? String ?? ""
            if ["succeeded", "failed", "cancelled"].contains(state) {
                if command.json { emit(jsonText(operation)) }
                else { Self.finishedLines(operation, id: operationID).forEach(emit) }
                return done.contains(state) ? 0 : 1
            }
            guard Date() < deadline else {
                say("koala: still \(TerminalText.escape(state)) after \(command.timeoutSeconds)s; " +
                    "operation \(TerminalText.escape(operationID)) continues")
                if command.json { emit(jsonText(operation)) }
                return 3
            }
            let until = Date().addingTimeInterval(delay)
            while Date() < until, !interrupt.raised { try? await Task.sleep(for: .milliseconds(50)) }
            delay = OperationWait.delay(after: delay, elapsed: Date().timeIntervalSince(began))
        }
    }
}

@main
struct KoalaCommand {
    static func main() async {
        ignoreSigPipe()  // L01C4: Linux has no SO_NOSIGPIPE
        #if os(Linux)
        // L09D: no core of a secret typed or piped in (credential set,
        // secret set, registry login).
        do { try CoreDumps.off(.none) } catch {
            say("koala: \(error); nothing was changed."); exit(1)
        }
        #endif
        let source = installInterruptHandler()
        if Array(CommandLine.arguments.dropFirst()) == ["--version"] {
            emit("koala \(installedVersion())"); exit(0)
        }
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch CLIHelp.request(arguments) {
        case .overview: emit(CLIHelp.overview(mascot: isatty(1) == 1)); exit(0)
        case .page(let name): emit(CLIHelp.page(name) ?? CLIHelp.overview()); exit(0)
        case .unknownTopic(let topic):
            say("koala: no help for '\(TerminalText.escape(topic))'.")
            say("Run 'koala --help' for a list of commands.")
            exit(2)
        case nil: break
        }
        let command: ParsedCommand
        do { command = try CLIArguments.parse(arguments) }
        catch let error as CLIUsageError {
            // C13: a short message and where to read more, not the whole help.
            switch error {
            case .noCommand:
                say(CLIHelp.overview(mascot: isatty(2) == 1))
            case .unknownCommand(let name):
                say("koala: '\(TerminalText.escape(name))' is not a koala command.")
                let group = name.split(separator: " ").first.map(String.init) ?? ""
                say(CLIHelp.group(group) != nil && name.contains(" ")
                    ? "Run 'koala \(group) --help' for its commands."
                    : "Run 'koala --help' for a list of commands.")
            case .needsSubcommand(let group):
                say(CLIHelp.page(group) ?? CLIHelp.overview())
            case .invalid(let message):
                CLIHelp.usageError(message, arguments: arguments).forEach(say)
            }
            exit(2)
        } catch { exit(2) }
        var configuration = KoalaClientConfiguration()
        if let socket = command.socket { configuration.socket = URL(fileURLWithPath: socket) }
        let code = await Runner(command: command, client: KoalaClient(configuration: configuration)).run()
        source.cancel()
        exit(code)
    }
}

/// SIGINT only marks the interrupt; the handler runs on a global queue and
/// must not be main-actor isolated.
nonisolated func installInterruptHandler() -> DispatchSourceSignal {
    installSignalSource(SIGINT) { interrupt.raise() }
}
