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
}

public enum CLIUsageError: Error, Equatable {
    case invalid(String)
}

public enum CLIArguments {
    public static let verbs: Set<String> = [
        "create", "list", "inspect", "start", "stop", "rm",
        "system-info", "system-start", "system-stop", "config-validate",
        "image-pull", "image-list", "image-prune", "runtime-update",
    ]
    static let groups: Set<String> = ["system", "config", "image", "runtime"]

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
                command.timeoutSeconds = seconds
            case "-f", "--file": command.file = try next()
            case "--stop-vms": command.stopVMs = true
            case "--export": command.export = true
            case "--bundle": command.bundle = try next()
            case "--rollback": command.rollback = true
            case "--registry-login": command.registryLogin = try next()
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
        case "create", "config-validate":
            try require(count == 0 && command.file != nil, "\(verb.replacingOccurrences(of: "-", with: " ")) -f FILE")
        case "list", "system-info", "system-start", "system-stop", "image-list", "image-prune":
            try require(count == 0, "\(verb.replacingOccurrences(of: "-", with: " ")) takes no argument")
        case "image-pull":
            try require(count == 1, "image pull REFERENCE")
        case "runtime-update":
            try require(count == 1 && command.bundle != nil,
                        "runtime update VM --bundle DIGEST [--rollback]")
        default:
            try require(count == 1, "\(verb) VM")
        }
        try require(!command.stopVMs || verb == "system-stop", "--stop-vms applies to system stop")
        try require(!command.export || verb == "inspect", "--export applies to inspect")
        try require(!command.rollback || verb == "runtime-update", "--rollback applies to runtime update")
        try require(command.registryLogin == nil || verb == "image-pull", "--registry-login applies to image pull")
        return command
    }

    static func usage() -> CLIUsageError {
        .invalid("expected a command: create, list, inspect, start, stop, rm, system info|start|stop, " +
                 "config validate, image pull|list|prune, runtime update")
    }
}
