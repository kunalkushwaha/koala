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
    public var verb: String
    public var arguments: [String] = []
    public var socket: String?
    public var json = false
    public var wait = false
    public var timeoutSeconds = 600
    public var file: String?
}

public enum CLIUsageError: Error, Equatable {
    case invalid(String)
}

public enum CLIArguments {
    public static let verbs: Set<String> = ["create", "list", "inspect", "start", "stop", "rm"]

    public static func parse(_ arguments: [String]) throws -> ParsedCommand {
        var parsed: ParsedCommand?
        var index = 0
        var socket: String?, json = false, wait = false, timeout = 600, file: String?
        var positional: [String] = []
        while index < arguments.count {
            let value = arguments[index]
            func next() throws -> String {
                index += 1
                guard index < arguments.count else { throw CLIUsageError.invalid("\(value) needs a value") }
                return arguments[index]
            }
            switch value {
            case "--socket": socket = try next()
            case "--json": json = true
            case "--wait": wait = true
            case "--timeout":
                guard let seconds = Int(try next()), (1...86_400).contains(seconds) else {
                    throw CLIUsageError.invalid("--timeout takes 1...86400 seconds")
                }
                timeout = seconds
            case "-f", "--file": file = try next()
            case "--":
                positional += arguments[(index + 1)...]; index = arguments.count; continue
            default:
                guard !value.hasPrefix("-") else { throw CLIUsageError.invalid("unknown option \(value)") }
                positional.append(value)
            }
            index += 1
        }
        guard let verb = positional.first, verbs.contains(verb) else {
            throw CLIUsageError.invalid("expected one of: \(verbs.sorted().joined(separator: ", "))")
        }
        parsed = ParsedCommand(verb: verb, arguments: Array(positional.dropFirst()), socket: socket,
                               json: json, wait: wait, timeoutSeconds: timeout, file: file)
        switch verb {
        case "create":
            guard parsed!.arguments.isEmpty, file != nil else {
                throw CLIUsageError.invalid("create -f FILE")
            }
        case "list":
            guard parsed!.arguments.isEmpty else { throw CLIUsageError.invalid("list takes no VM") }
        default:
            guard parsed!.arguments.count == 1 else { throw CLIUsageError.invalid("\(verb) VM") }
        }
        return parsed!
    }
}
