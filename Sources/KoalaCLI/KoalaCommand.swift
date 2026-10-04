import Darwin
import Foundation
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

func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
func emit(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }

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

struct Runner {
    let command: ParsedCommand
    let client: KoalaClient

    func run() async -> Int32 {
        do {
            switch command.verb {
            case "list": return try await list()
            case "inspect": return try await inspect()
            case "create": return try await create()
            case "start", "stop": return try await lifecycle(command.verb)
            case "rm": return try await remove()
            default: return 2
            }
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

    func inspect() async throws -> Int32 {
        let id = try await resolve(command.arguments[0])
        let (vm, _) = try await client.inspectVM(id: id)
        if command.json { emit(jsonText(vm)); return 0 }
        for key in ["id", "name", "mode", "observedState", "specGeneration", "currentRunId", "cleanupPolicy"] {
            emit("\(key): \(TerminalText.escape("\(vm[key] ?? "-")"))")
        }
        return 0
    }

    func create() async throws -> Int32 {
        let path = command.file!
        let data = path == "-"
            ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: path))
        _ = try ConfigurationParser.validate(data)
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let spec = document["spec"] else {
            throw CLIUsageError.invalid("the file has no VM spec")
        }
        let canonical = try ConfigurationParser.validateVMSpec(
            JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])).canonicalData
        return try await mutate(resource: nil) { key in
            try await client.createVM(spec: canonical, idempotencyKey: key)
        }
    }

    func lifecycle(_ action: String) async throws -> Int32 {
        let reference = command.arguments[0]
        let id = try await resolve(reference)
        return try await mutate(resource: id) { key in
            try await client.lifecycle(action, id: id, idempotencyKey: key)
        }
    }

    func remove() async throws -> Int32 {
        let id = try await resolve(command.arguments[0])
        // The removal is bound to the generation just resolved.
        let (_, etag) = try await client.inspectVM(id: id)
        return try await mutate(resource: id) { _ in
            try await client.removeVM(id: id, ifMatch: etag)
        }
    }

    /// One idempotency key for all attempts. An uncertain outcome is retried
    /// with the same key, never resubmitted under a new one.
    func mutate(resource: String?,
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
            say("accepted operation \(TerminalText.escape(operationID)) " +
                "(\(TerminalText.escape("\(receipt["kind"] ?? "")")))")
        }
        guard command.wait else {
            if command.json { emit(jsonText(receipt)) }
            else { emit("\(TerminalText.escape("\(receipt["state"] ?? "")")) \(TerminalText.escape(operationID))") }
            return receipt["state"] as? String == "failed" ? 1 : 0
        }
        let deadline = Date().addingTimeInterval(TimeInterval(command.timeoutSeconds))
        var delay = 0.25
        while true {
            if interrupt.raised {
                say("koala: stopped waiting; operation \(TerminalText.escape(operationID)) continues")
                if command.json { emit(jsonText(receipt)) }
                return 130
            }
            let operation = try await client.operation(id: operationID)
            let state = operation["state"] as? String ?? ""
            if ["succeeded", "failed", "cancelled"].contains(state) {
                if command.json { emit(jsonText(operation)) }
                else {
                    var line = "\(state) \(TerminalText.escape(operationID))"
                    if let code = operation["errorCode"] as? String { line += " \(TerminalText.escape(code))" }
                    emit(line)
                }
                return state == "succeeded" ? 0 : 1
            }
            guard Date() < deadline else {
                say("koala: still \(TerminalText.escape(state)) after \(command.timeoutSeconds)s; " +
                    "operation \(TerminalText.escape(operationID)) continues")
                if command.json { emit(jsonText(operation)) }
                return 3
            }
            let until = Date().addingTimeInterval(delay)
            while Date() < until, !interrupt.raised { try? await Task.sleep(for: .milliseconds(50)) }
            delay = min(delay * 2, 2)
        }
    }
}

@main
struct KoalaCommand {
    static func main() async {
        let source = installInterruptHandler()
        let command: ParsedCommand
        do { command = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst())) }
        catch CLIUsageError.invalid(let message) {
            say("koala: \(message)")
            say("usage: koala [--socket PATH] [--json] [--wait] [--timeout S] " +
                "create -f FILE | list | inspect VM | start VM | stop VM | rm VM")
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
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    let handler: @Sendable () -> Void = { interrupt.raise() }
    source.setEventHandler(handler: handler)
    source.activate()
    return source
}
