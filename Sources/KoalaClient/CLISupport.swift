import Foundation

// W07B3A: pure helpers of the `koala` CLI, kept testable.

public enum TerminalText {
    /// Escapes C0/C1 controls, DEL and bidirectional controls so untrusted
    /// text cannot drive the terminal. Printable text, including non-ASCII,
    /// passes through.
    public static func escape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let bidi: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D,
                                     0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || bidi.contains(v)
                || v == 0xFFFD {
                out += "\\u{" + String(v, radix: 16) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Decodes bytes as UTF-8, replacing invalid sequences, then escapes.
    public static func escape(bytes: Data) -> String {
        escape(String(decoding: bytes, as: UTF8.self))
    }
}

/// Human rendering of log entries (W08B1): guest bytes never reach the
/// terminal raw. Lines keep their newlines and tabs; every other control
/// byte is escaped. Gaps are reported on stderr.
public enum LogRenderer {
    public static func render(_ entry: [String: Any]) -> (stdout: String, stderr: String) {
        if let gap = entry["gap"] as? [String: Any] {
            let reason = TerminalText.escape(gap["reason"] as? String ?? "unknown")
            let bytes = (gap["bytes"] as? NSNumber)?.int64Value ?? 0
            // Producer-side (`missing`) loss has no host-known size.
            let size = bytes == 0 && reason == "missing" ? "unknown size" : "\(bytes) bytes"
            return ("", "[gap: \(size), \(reason)]\n")
        }
        guard let encoded = entry["data"] as? String, let data = Data(base64Encoded: encoded) else {
            return ("", "")
        }
        let text = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                line.split(separator: "\t", omittingEmptySubsequences: false)
                    .map { TerminalText.escape(String($0)) }.joined(separator: "\t")
            }
            .joined(separator: "\n")
        return entry["channel"] as? String == "stderr" ? ("", text) : (text, "")
    }
}

/// SSE event blocks for `koala events` (W08B2).
public enum EventRenderer {
    /// Parses one block into its `event` name and `data` object.
    public static func parse(_ block: Data) -> (name: String, data: [String: Any])? {
        var name = "message"
        var payload = ""
        for line in String(decoding: block, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(":") { continue }
            if line.hasPrefix("event: ") { name = String(line.dropFirst(7)) }
            if line.hasPrefix("data: ") { payload += line.dropFirst(6) }
        }
        guard !payload.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            return nil
        }
        return (name, object)
    }

    /// One escaped line per event; gaps are reported for stderr.
    public static func render(name: String, data: [String: Any]) -> (stdout: String, stderr: String) {
        if name == "event-gap" {
            return ("", "[event gap: from \(data["from"] ?? "?"), first available \(data["firstAvailable"] ?? "?")]\n")
        }
        var fields = ["\(data["sequence"] ?? "?")", "\(data["recordedAt"] ?? "-")", name]
        for (key, label) in [("vmId", "vm"), ("runId", "run"), ("operationId", "op"), ("executionId", "exec"),
                             ("transition", "transition"), ("errorCode", "error"), ("count", "count")] {
            if let value = data[key] { fields.append("\(label)=\(value)") }
        }
        return (TerminalText.escape(fields.joined(separator: " ")) + "\n", "")
    }
}

/// S01B2B: the human `koala inspect` network lines. Every value is escaped;
/// a listener is shown only while the VM's session is attached.
public enum InspectRenderer {
    public static func networkLines(_ value: Any?) -> [String] {
        guard let network = value as? [String: Any] else { return [] }
        var lines = ["attached: \((network["attached"] as? Bool) == true)"]
        for case let entry as [String: Any] in network["published"] as? [Any] ?? [] {
            func text(_ key: String) -> String { TerminalText.escape("\(entry[key] ?? "-")") }
            let host = text("hostAddress").contains(":") ? "[\(text("hostAddress"))]" : text("hostAddress")
            lines.append("published: \(text("protocol")) \(host):\(text("hostPort")) -> \(text("guestPort")) (\(text("scope")))")
        }
        return lines
    }
}

public enum FlagSpec {
    /// The VM spec described by `create` flags (validated by the caller).
    public static func make(_ command: ParsedCommand) -> [String: Any] {
        var spec: [String: Any] = ["name": command.arguments[0], "mode": command.mode ?? "environment"]
        // `--image catalog:NAME` is the documented spelling of `--catalog NAME`.
        let catalog = command.catalog
            ?? command.image.flatMap { $0.hasPrefix("catalog:") ? String($0.dropFirst(8)) : nil }
        if let catalog {
            spec["image"] = ["kind": "catalog", "reference": catalog, "platform": "linux/arm64"]
        } else if let image = command.image {
            spec["image"] = ["kind": "oci", "reference": image, "platform": "linux/arm64"]
        }
        if let profile = command.profile { spec["profile"] = profile }
        if command.cpus != nil || command.memoryMiB != nil || command.diskMiB != nil {
            spec["resources"] = ["vcpus": command.cpus ?? 1, "memoryMiB": command.memoryMiB ?? 512,
                                 "diskMiB": command.diskMiB ?? 1024]
        }
        return spec
    }
}

public enum NameResolution: Equatable, Sendable {
    case resolved(String)
    case notFound
    case ambiguous([String])

    /// An exact ID wins; otherwise exactly one exact name must match.
    public static func resolve(_ reference: String, among vms: [(id: String, name: String)])
        -> NameResolution {
        if vms.contains(where: { $0.id == reference }) { return .resolved(reference) }
        let named = vms.filter { $0.name == reference }.map(\.id).sorted()
        switch named.count {
        case 0: return .notFound
        case 1: return .resolved(named[0])
        default: return .ambiguous(named)
        }
    }
}

public enum LogTarget {
    /// A canonical (lowercase) VM UUID, usable after the VM is deleted.
    public static func isVMID(_ reference: String) -> Bool {
        UUID(uuidString: reference)?.uuidString.lowercased() == reference
    }
}

public struct ParsedCommand: Equatable, Sendable {
    /// One of `CLIArguments.verbs`; two-word commands are joined with "-".
    public var verb: String
    public var arguments: [String] = []
    public var socket: String?
    public var json = false
    public var wait = false
    public var timeoutSeconds = 600
    public var file: String?
    public var stopVMs = false
    public var export = false
    public var bundle: String?
    public var rollback = false
    public var registryLogin: String?
    /// Flag-based creation (W07C).
    public var image: String?
    public var catalog: String?
    public var profile: String?
    public var mode: String?
    public var cpus: Int?
    public var memoryMiB: Int?
    public var diskMiB: Int?
    /// `logs` (W08B1).
    public var execution: String?
    public var serial = false
    public var follow = false
    public var run: String?
    /// `events` (W08B2).
    public var vm: String?
    /// `run`, `exec`, `attach` (W09A1).
    public var interactive = false
    public var terminal = false
    public var user: String?
    public var workdir: String?
    public var environment: [String: String] = [:]
    public var resultFile: String?
    public var detach = false
    public var noStdin = false
    public var cursor: UInt64?
    public var remove = false
    public var hasTimeout = false
}

/// W09A1: shell exit codes for a durable execution result. The result's
/// `reason` is always kept beside the code, so collisions stay visible.
public enum ExecutionExit {
    public static let timedOut: Int32 = 124
    public static let uncertain: Int32 = 125
    public static let cancelled: Int32 = 130

    public static func code(reason: String?, exitCode: Int?, signal: Int?) -> Int32 {
        switch reason {
        case "exited": return Int32(clamping: max(0, min(exitCode ?? 0, 255)))
        case "signaled": return Int32(clamping: 128 + max(1, min(signal ?? 1, 127)))
        case "timed_out": return timedOut
        case "cancelled": return cancelled
        default: return uncertain
        }
    }

    public static func code(result: [String: Any]) -> Int32 {
        code(reason: result["reason"] as? String, exitCode: (result["exitCode"] as? NSNumber)?.intValue,
             signal: (result["signal"] as? NSNumber)?.intValue)
    }
}

/// W09A1: the PTY detach escape, `Ctrl-]` then `d`. Bytes that are not the
/// sequence are forwarded unchanged, including a lone `Ctrl-]`.
public struct DetachEscape: Sendable {
    public static let prefix: UInt8 = 0x1d
    private var pending = false
    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> (forward: [UInt8], detach: Bool) {
        var forward: [UInt8] = []
        forward.reserveCapacity(bytes.count)
        for byte in bytes {
            if pending {
                pending = false
                if byte == UInt8(ascii: "d") { return (forward, true) }
                forward.append(Self.prefix)
                if byte == Self.prefix { pending = true; continue }
                forward.append(byte)
            } else if byte == Self.prefix {
                pending = true
            } else {
                forward.append(byte)
            }
        }
        return (forward, false)
    }
}

/// W09A1: `--json` may never share stdout with workload bytes.
public enum ExecutionOutputPolicy {
    public static func jsonAllowed(verb: String, detach: Bool, resultFile: String?) -> Bool {
        switch verb {
        case "execution-inspect", "execution-cancel": return true
        case "run": return detach || resultFile != nil
        case "exec", "attach": return resultFile != nil
        default: return true
        }
    }
}

public enum CLIUsageError: Error, Equatable {
    case invalid(String)
}

public enum CLIArguments {
    public static let verbs: Set<String> = [
        "create", "list", "inspect", "start", "stop", "rm",
        "system-info", "system-start", "system-stop", "config-validate",
        "image-pull", "image-list", "image-prune", "runtime-update", "logs", "events",
        "run", "exec", "attach", "execution-inspect", "execution-cancel",
    ]
    static let groups: Set<String> = ["system", "config", "image", "runtime", "execution"]

    public static func parse(_ arguments: [String]) throws -> ParsedCommand {
        var command = ParsedCommand(verb: "")
        var positional: [String] = []
        var index = 0
        while index < arguments.count {
            let value = arguments[index]
            func next() throws -> String {
                index += 1
                guard index < arguments.count else { throw CLIUsageError.invalid("\(value) needs a value") }
                return arguments[index]
            }
            switch value {
            case "--socket": command.socket = try next()
            case "--json": command.json = true
            case "--wait": command.wait = true
            case "--timeout":
                guard let seconds = Int(try next()), (1...86_400).contains(seconds) else {
                    throw CLIUsageError.invalid("--timeout takes 1...86400 seconds")
                }
                command.timeoutSeconds = seconds; command.hasTimeout = true
            case "-i": command.interactive = true
            case "-t": command.terminal = true
            case "-it", "-ti": command.interactive = true; command.terminal = true
            case "--user": command.user = try next()
            case "--workdir": command.workdir = try next()
            case "--env":
                let pair = try next()
                guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
                    throw CLIUsageError.invalid("--env takes KEY=VALUE")
                }
                command.environment[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
            case "--result-file": command.resultFile = try next()
            case "--detach": command.detach = true
            case "--no-stdin": command.noStdin = true
            case "--rm": command.remove = true
            case "--cursor":
                guard let value = UInt64(try next()) else { throw CLIUsageError.invalid("--cursor takes an integer") }
                command.cursor = value
            case "-f", "--file": command.file = try next()
            case "--stop-vms": command.stopVMs = true
            case "--export": command.export = true
            case "--bundle": command.bundle = try next()
            case "--rollback": command.rollback = true
            case "--registry-login": command.registryLogin = try next()
            case "--execution": command.execution = try next()
            case "--serial": command.serial = true
            case "--follow": command.follow = true
            case "--run": command.run = try next()
            case "--vm": command.vm = try next()
            case "--image": command.image = try next()
            case "--catalog": command.catalog = try next()
            case "--profile": command.profile = try next()
            case "--mode": command.mode = try next()
            case "--cpus", "--memory", "--disk":
                guard let number = Int(try next()), number > 0 else {
                    throw CLIUsageError.invalid("\(value) takes a positive integer")
                }
                switch value {
                case "--cpus": command.cpus = number
                case "--memory": command.memoryMiB = number
                default: command.diskMiB = number
                }
            case "--":
                positional += arguments[(index + 1)...]; index = arguments.count; continue
            default:
                guard !value.hasPrefix("-") else { throw CLIUsageError.invalid("unknown option \(value)") }
                positional.append(value)
            }
            index += 1
        }
        guard var verb = positional.first else { throw usage() }
        positional.removeFirst()
        if groups.contains(verb) {
            guard let sub = positional.first else { throw usage() }
            verb += "-" + sub
            positional.removeFirst()
        }
        guard verbs.contains(verb) else { throw usage() }
        command.verb = verb
        command.arguments = positional
        let count = positional.count
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw CLIUsageError.invalid(message) }
        }
        switch verb {
        case "create":
            let flags = command.image != nil || command.catalog != nil
            try require((count == 0 && command.file != nil && !flags)
                         || (count == 1 && command.file == nil && (command.image != nil) != (command.catalog != nil)),
                         "create -f FILE | create NAME (--image REF | --catalog NAME) [--profile P] " +
                         "[--mode M] [--cpus N] [--memory MiB] [--disk MiB]")
        case "config-validate":
            try require(count == 0 && command.file != nil, "config validate -f FILE")
        case "list", "system-info", "system-start", "system-stop", "image-list", "image-prune":
            try require(count == 0, "\(verb.replacingOccurrences(of: "-", with: " ")) takes no argument")
        case "image-pull":
            try require(count == 1, "image pull REFERENCE")
        case "runtime-update":
            try require(count == 1 && command.bundle != nil,
                        "runtime update VM --bundle DIGEST [--rollback]")
        case "events":
            try require(count == 0, "events [--vm VM] [--follow] [--json]")
        case "logs":
            try require(count == 1 && (command.execution != nil) != command.serial,
                        "logs VM (--execution ID | --serial) [--run ID] [--follow] [--json]")
        case "exec":
            try require(count >= 2, "exec [-it] [--user U] [--workdir DIR] [--env K=V] [--timeout S] " +
                        "[--result-file PATH] VM -- ARGV...")
        case "run":
            try require(count >= 1 && command.image != nil && command.catalog == nil && command.file == nil,
                        "run [-it] --image REF [--profile P] [--cpus N] [--memory MiB] [--disk MiB] " +
                        "[--timeout S] [--detach] [--result-file PATH] -- ARGV...")
            try require(!(command.detach && (command.interactive || command.terminal)), "--detach excludes -i and -t")
        case "attach":
            try require(count == 1, "attach [--no-stdin] [--cursor N] [--result-file PATH] EXECUTION")
        case "execution-inspect", "execution-cancel":
            try require(count == 1, "execution inspect|cancel EXECUTION")
        default:
            try require(count == 1, "\(verb) VM")
        }
        try require(!command.stopVMs || verb == "system-stop", "--stop-vms applies to system stop")
        try require(!command.export || verb == "inspect", "--export applies to inspect")
        try require(!command.rollback || verb == "runtime-update", "--rollback applies to runtime update")
        let creationFlags: [Any?] = [command.image, command.catalog, command.profile, command.mode,
                                     command.cpus, command.memoryMiB, command.diskMiB]
        try require(["create", "run"].contains(verb) || creationFlags.allSatisfy { $0 == nil },
                    "image, profile, mode and resource flags apply to create and run")
        try require(command.mode == nil || verb == "create", "--mode applies to create")
        try require(!(command.interactive || command.terminal) || ["exec", "run"].contains(verb),
                    "-i and -t apply to exec and run")
        try require((command.user == nil && command.workdir == nil && command.environment.isEmpty) || verb == "exec",
                    "--user, --workdir and --env apply to exec")
        try require(command.resultFile == nil || ["exec", "run", "attach"].contains(verb),
                    "--result-file applies to exec, run and attach")
        try require(!command.detach || verb == "run", "--detach applies to run")
        try require(!command.remove || verb == "run", "--rm applies to run")
        try require((!command.noStdin && command.cursor == nil) || verb == "attach",
                    "--no-stdin and --cursor apply to attach")
        try require(!command.json || ExecutionOutputPolicy.jsonAllowed(
                        verb: verb, detach: command.detach, resultFile: command.resultFile),
                    "--json cannot share stdout with workload bytes; use --result-file or --detach")
        try require(!command.terminal || !command.json || command.resultFile != nil, "-t with --json needs --result-file")
        try require(command.registryLogin == nil || verb == "image-pull", "--registry-login applies to image pull")
        try require(verb == "logs" || (command.execution == nil && !command.serial && command.run == nil),
                    "--execution, --serial and --run apply to logs")
        try require(!command.follow || ["logs", "events"].contains(verb), "--follow applies to logs and events")
        try require(command.vm == nil || verb == "events", "--vm applies to events")
        return command
    }

    static func usage() -> CLIUsageError {
        .invalid("expected a command: create, list, inspect, start, stop, rm, run, exec, attach, " +
                 "execution inspect|cancel, system info|start|stop, config validate, " +
                 "image pull|list|prune, runtime update, logs, events")
    }
}
