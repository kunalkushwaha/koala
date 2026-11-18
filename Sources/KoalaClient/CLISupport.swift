import Foundation
import KoalaSystem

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
        // Serial consoles end lines with CR LF, which Swift treats as one
        // Character; normalize it so lines split instead of being escaped.
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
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

    /// One escaped line per event; gaps are reported for stderr. C29: the
    /// time (local), the event, the VM's short ID and what happened; the
    /// sequence and the run, operation and execution IDs are in `--json`.
    public static func render(name: String, data: [String: Any], timeZone: TimeZone = .current) -> (stdout: String, stderr: String) {
        if name == "event-gap" {
            return ("", "[event gap: from \(data["from"] ?? "?"), first available \(data["firstAvailable"] ?? "?")]\n")
        }
        var fields = [time(data["recordedAt"] as? String, timeZone), name.padding(toLength: max(20, name.count), withPad: " ", startingAt: 0)]
        if let vm = data["vmId"] as? String { fields.append("vm " + String(vm.prefix(8))) }
        // C37 (#413): the CLI adds a failed create's VM name, from its operation.
        if let vmName = data["vmName"] as? String { fields.append("name=" + vmName) }
        var facts: [String] = []
        // W08D3: a flow.denied transition is what was refused.
        let transitionLabel = name == "flow.denied" ? "denied" : "transition"
        // C32: an execution's `count` is its exit status or signal.
        let countLabel = name != "execution.terminal" ? "count"
            : ["exited": "exit", "signaled": "signal"][data["transition"] as? String ?? ""] ?? "status"
        for (key, label) in [("transition", transitionLabel), ("errorCode", "error"), ("count", countLabel)] {
            if let value = data[key] { facts.append("\(label)=\(value)") }
        }
        // W08D2: the grants' digest, shortened as inspect shortens digests.
        // C32: network.attached's is the compiled network policy's (what the
        // VM may reach), not the spec's grants, so it has its own label.
        if let digest = data["grantDigest"] as? String {
            let label = name == "network.attached" ? "network" : "grants"
            facts.append("\(label)=\(digest.hasPrefix("sha256:") && digest.count > 19 ? String(digest.prefix(19)) + "…" : digest)")
        }
        if !facts.isEmpty { fields.append(facts.joined(separator: " ")) }
        let line = fields.joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return (TerminalText.escape(line) + "\n", "")
    }

    /// An event's time as `2026-11-05 13:52:49` in `timeZone`; `-` when it
    /// is missing, and the text as is when it doesn't parse.
    static func time(_ text: String?, _ timeZone: TimeZone) -> String {
        guard let text else { return "-" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { return text }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}

public enum FlagSpec {
    /// The VM spec described by `create` flags (validated by the caller).
    public static func make(_ command: ParsedCommand) throws -> [String: Any] {
        var spec: [String: Any] = ["name": command.arguments[0], "mode": command.mode ?? "environment"]
        // `--image catalog:NAME` is the documented spelling of `--catalog NAME`.
        let catalog = command.catalog
            ?? command.image.flatMap { $0.hasPrefix("catalog:") ? String($0.dropFirst(8)) : nil }
        if let catalog {
            spec["image"] = ["kind": "catalog", "reference": catalog, "platform": HostPlatform.guest]
        } else if let image = command.image {
            spec["image"] = ["kind": "oci", "reference": image, "platform": HostPlatform.guest]
        }
        if let profile = command.profile { spec["profile"] = profile }
        if command.cpus != nil || command.memoryMiB != nil || command.diskMiB != nil {
            // C32: a value not given is the profile's default, as when none is.
            let full = (command.profile ?? (catalog == nil ? "lean" : "full")) == "full"
            spec["resources"] = ["vcpus": command.cpus ?? (full ? 2 : 1),
                                 "memoryMiB": command.memoryMiB ?? (full ? 1024 : 256),
                                 "diskMiB": command.diskMiB ?? (full ? 8192 : 1024)]
        }
        var process: [String: Any] = [:]
        if let trailing = command.trailing, !trailing.isEmpty { process["arguments"] = trailing }
        if let entrypoint = command.entrypoint { process["entrypoint"] = [entrypoint] }
        if !command.environment.isEmpty { process["environment"] = command.environment }
        if let user = command.user { process["user"] = user }
        if let workdir = command.workdir { process["workingDirectory"] = workdir }
        if !process.isEmpty { spec["process"] = process }
        let allow = try command.brokers.map(broker) + command.hostServices.map(hostService) + command.domains.map(domain)
        if !command.publish.isEmpty || command.noInternet || !allow.isEmpty {
            spec["network"] = ["internet": !command.noInternet, "allow": allow,
                               "publish": try command.publish.map(publish)] as [String: Any]
        }
        if !command.volumes.isEmpty { spec["volumes"] = try command.volumes.map(volume) }
        if !command.mounts.isEmpty { spec["shares"] = try command.mounts.map(mount) }
        let secrets = try command.secretEnv.map(secretEnvironment) + command.secretFile.map(secretFile)
        if !secrets.isEmpty { spec["secrets"] = secrets }
        return spec
    }

    // MARK: Process, network and secret flags (W11)

    /// `GRANT=POLICY`: the guest reaches GRANT.broker.koala.internal.
    public static func broker(_ text: String) throws -> [String: Any] {
        let parts = text.split(separator: "=", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, isName(parts[0], max: 64), isName(parts[1], max: 64) else {
            throw CLIUsageError.invalid("--broker takes GRANT=POLICY, two names")
        }
        return ["kind": "broker", "name": parts[0], "policy": parts[1]]
    }

    /// `ADDR:PORT[,PORT…][/tcp|/udp]`, for a service on this Mac.
    public static func hostService(_ text: String) throws -> [String: Any] {
        var body = text, proto = "tcp"
        if let slash = body.lastIndex(of: "/") {
            proto = String(body[body.index(after: slash)...]); body = String(body[..<slash])
        }
        guard ["tcp", "udp"].contains(proto), let colon = body.lastIndex(of: ":") else {
            throw CLIUsageError.invalid("--host-service takes ADDR:PORT[,PORT...][/tcp|/udp]")
        }
        var address = String(body[..<colon])
        if address.hasPrefix("["), address.hasSuffix("]") { address = String(address.dropFirst().dropLast()) }
        let ports = body[body.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
        guard !address.isEmpty, !ports.isEmpty, ports.allSatisfy({ ($0 ?? 0) >= 1 && ($0 ?? 0) <= 65_535 }) else {
            throw CLIUsageError.invalid("--host-service takes ADDR:PORT[,PORT...][/tcp|/udp], ports 1-65535")
        }
        return ["kind": "host-service", "address": address, "protocol": proto, "ports": ports.map { $0! }]
    }

    /// W19B: `NAME[:PORT[,PORT…]]`, a host the VM may reach with the internet
    /// off; the port defaults to 443. The name is lowercased and a trailing
    /// dot dropped; `*.suffix` names any subdomain.
    public static func domain(_ text: String) throws -> [String: Any] {
        let usage = "--domain takes NAME[:PORT[,PORT...]], a host name such as pypi.org or *.example.com, ports 1-65535"
        var name = text, ports = [443]
        if let colon = text.lastIndex(of: ":") {
            name = String(text[..<colon])
            let values = text[text.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false)
                .map { Int($0) }
            guard !values.isEmpty, values.allSatisfy({ ($0 ?? 0) >= 1 && ($0 ?? 0) <= 65_535 }),
                  Set(values.map { $0! }).count == values.count else { throw CLIUsageError.invalid(usage) }
            ports = values.map { $0! }
        }
        name = name.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard DomainName.isValidGrant(name) else { throw CLIUsageError.invalid(usage) }
        if let problem = DomainName.publicSuffixProblem(name) {
            // #485 N3: the example is a host under the refused suffix itself.
            let suffix = name.hasPrefix("*.") ? String(name.dropFirst(2)) : name
            throw CLIUsageError.invalid(
                "--domain \(name) \(problem); grant a host under it (www.example.\(suffix), say); nothing was changed")
        }
        return ["kind": "domain", "name": name, "ports": ports]
    }

    /// `NAME=VAR`: the secret NAME as the guest environment variable VAR.
    public static func secretEnvironment(_ text: String) throws -> [String: Any] {
        guard let equals = text.firstIndex(of: "="), CredentialNames.validSecret(String(text[..<equals])) else {
            throw CLIUsageError.invalid("--secret-env takes NAME=VARIABLE, NAME a stored secret's name")
        }
        let variable = String(text[text.index(after: equals)...])
        guard variable.first.map({ $0 == "_" || ($0.isASCII && $0.isLetter) }) == true,
              variable.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) })
        else { throw CLIUsageError.invalid("--secret-env takes NAME=VARIABLE, VARIABLE a variable name") }
        return ["name": String(text[..<equals]), "mode": "environment", "variable": variable]
    }

    /// `NAME=/PATH`: the secret NAME as a file in the guest.
    public static func secretFile(_ text: String) throws -> [String: Any] {
        guard let equals = text.firstIndex(of: "="), CredentialNames.validSecret(String(text[..<equals])),
              text[text.index(after: equals)...].hasPrefix("/")
        else { throw CLIUsageError.invalid("--secret-file takes NAME=/guest/path") }
        return ["name": String(text[..<equals]), "mode": "file", "destination": String(text[text.index(after: equals)...])]
    }

    /// A grant or policy name: letters, digits, `.`, `_`, `-`, starting alphanumeric.
    private static func isName(_ text: String, max: Int) -> Bool {
        (1...max).contains(text.utf8.count) && text.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } == true
            && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    // MARK: Authority flags (W09A2A)

    /// `[ADDR:]HOSTPORT:GUESTPORT[/tcp|/udp]`; ADDR defaults to 127.0.0.1 and a
    /// non-loopback ADDR (including 0.0.0.0) is `scope: lan`, as S01B1 requires.
    public static func publish(_ text: String) throws -> [String: Any] {
        var body = text, proto = "tcp"
        if let slash = body.lastIndex(of: "/") {
            proto = String(body[body.index(after: slash)...]); body = String(body[..<slash])
        }
        guard ["tcp", "udp"].contains(proto) else { throw CLIUsageError.invalid("--publish protocol must be tcp or udp") }
        var address = "127.0.0.1", ports = body
        if body.hasPrefix("[") {
            guard let close = body.firstIndex(of: "]"), body[body.index(after: close)...].hasPrefix(":") else {
                throw CLIUsageError.invalid("--publish takes [ADDR:]HOSTPORT:GUESTPORT[/tcp|/udp]")
            }
            address = String(body[body.index(after: body.startIndex)..<close])
            ports = String(body[body.index(close, offsetBy: 2)...])
        } else {
            let parts = body.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 3 { address = parts[0]; ports = parts[1] + ":" + parts[2] }
            else if parts.count != 2 { throw CLIUsageError.invalid("--publish takes [ADDR:]HOSTPORT:GUESTPORT[/tcp|/udp]") }
        }
        let numbers = ports.split(separator: ":", omittingEmptySubsequences: false)
        guard numbers.count == 2, let host = Int(numbers[0]), let guest = Int(numbers[1]),
              (0...65_535).contains(host), (1...65_535).contains(guest) else {
            throw CLIUsageError.invalid("--publish ports: HOSTPORT 0-65535 (0 lets the host choose), GUESTPORT 1-65535")
        }
        let loopback = address.hasPrefix("127.") || address == "::1"
        return ["protocol": proto, "scope": loopback ? "loopback" : "lan", "hostAddress": address,
                "hostPort": host, "guestPort": guest]
    }

    /// `NAME:/guest/path[:ro|:rw]` (default rw).
    public static func volume(_ text: String) throws -> [String: Any] {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count), !parts[0].isEmpty, parts[1].hasPrefix("/"),
              let readOnly = Self.readOnly(parts.count == 3 ? parts[2] : "rw") else {
            throw CLIUsageError.invalid("--volume takes NAME:/guest/path[:ro|:rw]")
        }
        return ["name": parts[0], "destination": parts[1], "readOnly": readOnly]
    }

    /// `/host/dir:/guest/path[:ro|:rw]` (default ro); the host path is absolute.
    public static func mount(_ text: String) throws -> [String: Any] {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count), parts[0].hasPrefix("/"), parts[1].hasPrefix("/"),
              let readOnly = Self.readOnly(parts.count == 3 ? parts[2] : "ro") else {
            throw CLIUsageError.invalid("--mount takes /host/dir:/guest/path[:ro|:rw]")
        }
        return ["source": parts[0], "destination": parts[1], "readOnly": readOnly]
    }

    private static func readOnly(_ mode: String) -> Bool? {
        switch mode { case "ro": true; case "rw": false; default: nil }
    }

    /// What the spec asks the host for, one line per entry, printed before
    /// submission; values are escaped.
    /// An omitted publication scope is loopback: the only scope a spec may
    /// leave implicit (a non-loopback address must state `lan`).
    /// W14B: `templateInternet` is a template's own choice; when the spec's
    /// differs, `--internet` or `--no-internet` changed it, and the line says so.
    public static func authorityLines(_ spec: [String: Any], templateInternet: Bool? = nil) -> [String] {
        func text(_ value: Any?) -> String { TerminalText.escape("\(value ?? "-")") }
        var lines: [String] = []
        for case let entry as [String: Any] in (spec["network"] as? [String: Any])?["publish"] as? [Any] ?? [] {
            let address = text(entry["hostAddress"])
            lines.append("publish \(text(entry["protocol"])) \(address.contains(":") ? "[\(address)]" : address):" +
                         "\(text(entry["hostPort"])) -> \(text(entry["guestPort"])) (\(text(entry["scope"] ?? "loopback")))")
        }
        for case let entry as [String: Any] in spec["volumes"] as? [Any] ?? [] {
            lines.append("volume \(text(entry["name"])) -> \(text(entry["destination"])) (\(entry["readOnly"] as? Bool == true ? "ro" : "rw"))")
        }
        for case let entry as [String: Any] in spec["shares"] as? [Any] ?? [] {
            lines.append("mount \(text(entry["source"])) -> \(text(entry["destination"])) (\(entry["readOnly"] as? Bool == true ? "ro" : "rw"))")
        }
        // W11: the rest of the VM's reach.
        let network = spec["network"] as? [String: Any]
        let internet = (network?["internet"] as? Bool) != false
        lines.append("internet \(internet ? "on" : "off")" + (templateInternet.map { $0 == internet } == false
            ? " (\(internet ? "--internet" : "--no-internet"); the template has it \(internet ? "off" : "on"))" : ""))
        for case let entry as [String: Any] in network?["allow"] as? [Any] ?? [] {
            let ports = (entry["ports"] as? [Any] ?? []).map { text($0) }.joined(separator: ",")
            switch entry["kind"] as? String {
            case "broker": lines.append("broker \(text(entry["name"])) -> policy \(text(entry["policy"]))")
            case "host-service": lines.append("host-service \(text(entry["address"])):\(ports)/\(text(entry["protocol"] ?? "tcp"))")
            case "lan": lines.append("lan \(text(entry["cidr"])):\(ports)/\(text(entry["protocol"] ?? "tcp"))")
            case "domain": lines.append("domain \(text(entry["name"])):\(ports)/tcp")
            default: lines.append("grant \(text(entry["kind"]))")
            }
        }
        for case let entry as [String: Any] in spec["secrets"] as? [Any] ?? [] {
            lines.append(entry["variable"] != nil ? "secret \(text(entry["name"])) -> $\(text(entry["variable"]))"
                         : "secret \(text(entry["name"])) -> file \(text(entry["destination"]))")
        }
        return lines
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
    /// `create` authority flags and `volume create` (W09A2A).
    public var publish: [String] = []
    public var volumes: [String] = []
    public var mounts: [String] = []
    public var size: String?
    /// `cp` (W09A2B).
    public var replace = false
    public var transferHelper: String?
    /// `registry login` and `secret set` (W09A3). Values never arrive in argv.
    public var username: String?
    public var passwordStdin = false
    public var valueStdin = false
    /// `system install|uninstall` (R02A).
    public var root: String?
    public var registryLeafSHA256: String?
    public var purge = false
    public var yes = false
    /// `policy create` (B01B1).
    public var template: String?
    public var credential: String?
    public var origin: String?
    public var tlsPin: String?
    public var allow: [String] = []
    public var models: [String] = []
    /// `policy test --field NAME=VALUE` (B01F1): a request body's fields.
    public var fields: [Setting] = []
    public var printOnly = false
    /// `policy create --template github` (B01C1).
    public var appId: String?
    public var installationId: Int?
    public var repos: [String] = []
    /// `create` process, network and secret flags (W11).
    public var entrypoint: String?
    public var noInternet = false
    /// W14B: `create --template T --internet`.
    public var internet = false
    public var brokers: [String] = []
    public var hostServices: [String] = []
    /// W19B: `create --domain NAME[:PORTS]`.
    public var domains: [String] = []
    public var secretEnv: [String] = []
    public var secretFile: [String] = []
    /// The words after `--`, also in `arguments` (W11: `create NAME -- ARG…`).
    public var trailing: [String]?
    /// W14: `--set NAME=VALUE` for `create --template` and `template inspect`, in order.
    public var settings: [Setting] = []
    /// W15: `template update --source URL`.
    public var source: String?

    public struct Setting: Equatable, Sendable {
        public let name: String
        public let value: String
    }
}

/// W09A3: the server's shapes for registries and secret names, checked
/// before any request.
public enum CredentialNames {
    public static func validRegistry(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && !value.contains("://")
            && !value.contains(where: { "/?#@ \t\n\\".contains($0) })
    }

    /// B01C1: `--repo OWNER/NAME`, as GitHub names them.
    public static func validRepository(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...39).contains(parts[0].utf8.count), (1...100).contains(parts[1].utf8.count),
              parts[1] != ".", parts[1] != ".." else { return false }
        return parts[0].utf8.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "-") }
            && parts[1].utf8.allSatisfy { isAlphanumeric($0) || [UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_")].contains($0) }
    }

    public static func validSecret(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...128).contains(bytes.count), let first = bytes.first, isAlphanumeric(first) else { return false }
        return bytes.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".")
            || $0 == UInt8(ascii: "_") }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
    }
}

/// W09A2B: one side of `cp`. A VM side is `VM:/absolute/path`, where `VM`
/// has the shape of a VM name or ID; anything else is a host path (write
/// `./a:b` for a host name containing a colon).
public enum CopySide: Equatable, Sendable {
    case host(String)
    case guest(vm: String, path: String)

    public static func parse(_ text: String) throws -> CopySide {
        guard let colon = text.firstIndex(of: ":") else { return .host(text) }
        let vm = String(text[..<colon])
        guard vm.range(of: "^[a-z0-9][a-z0-9-]{0,63}$", options: .regularExpression) != nil else {
            return .host(text)
        }
        let path = String(text[text.index(after: colon)...])
        guard path.hasPrefix("/") else {
            throw CLIUsageError.invalid("the guest path in \(text) must be absolute (write ./\(text) for a host path)")
        }
        guard path == "/" || !path.hasSuffix("/") else {
            throw CLIUsageError.invalid("the guest path in \(text) names the entry itself; drop the trailing /")
        }
        return .guest(vm: vm, path: path)
    }

    /// The (host, guest) pair and the direction; exactly one side is a VM.
    public static func pair(_ source: String, _ destination: String) throws
        -> (host: String, vm: String, guestPath: String, toGuest: Bool) {
        switch (try parse(source), try parse(destination)) {
        case (.host(let host), .guest(let vm, let path)): return (host, vm, path, true)
        case (.guest(let vm, let path), .host(let host)): return (host, vm, path, false)
        default: throw CLIUsageError.invalid("cp needs exactly one VM:/path side")
        }
    }
}

/// W09A2A: volume sizes, `<n>MiB` or `<n>GiB` (a bare number is MiB), from
/// the storage layer's 128 MiB minimum to 1 TiB.
public enum VolumeSize {
    public static let minimumMiB: Int64 = 128
    public static func parseMiB(_ text: String) -> Int64? {
        let lower = text.lowercased()
        let (digits, unit): (Substring, Int64) =
            lower.hasSuffix("gib") ? (lower.dropLast(3), 1024)
            : lower.hasSuffix("mib") ? (lower.dropLast(3), 1)
            : (Substring(lower), 1)
        guard let value = Int64(digits), value > 0,
              value <= Int64.max / unit, (minimumMiB...(1 << 20)).contains(value * unit) else { return nil }
        return value * unit
    }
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

/// C31 (#383, the user: "koala should stop printing extra booking lines"): what
/// `exec`, `run` and `attach` print besides the command's own output. A person at a
/// terminal (stderr is a terminal) sees only the command's output, and one line when
/// it doesn't succeed; piped output, as scripts and harnesses read it, keeps every
/// line as before.
public enum ExecutionNotice {
    /// `exec`'s `execution ID` line and `run`'s `accepted job …` line.
    public static func showsStart(stderrIsTerminal: Bool) -> Bool { !stderrIsTerminal }

    /// The final `koala: execution ID REASON (exit N)` line.
    public static func showsOutcome(stderrIsTerminal: Bool, code: Int32) -> Bool {
        !stderrIsTerminal || code != 0
    }

    /// `run --detach` in a terminal: the one ID a person needs, and what to do with it.
    public static func detached(executionID: String) -> String {
        "started; follow it with: koala attach \(executionID)"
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
    /// C13: no command at all, an unknown one, or a group without its
    /// subcommand ("volume").
    case noCommand
    case unknownCommand(String)
    case needsSubcommand(String)
}

public enum CLIArguments {
    public static let verbs: Set<String> = [
        "create", "list", "inspect", "start", "stop", "rm", "edit",
        "system-info", "system-check", "system-start", "system-stop", "system-install", "system-uninstall", "config-validate",
        "image-pull", "image-list", "image-prune", "runtime-update", "logs", "events",
        "run", "exec", "attach", "execution-inspect", "execution-cancel", "operation-inspect",
        "volume-create", "volume-list", "volume-rm", "console", "stats", "cp",
        "registry-login", "registry-logout", "secret-set", "secret-inspect", "secret-rm", "update",
        "credential-set", "credential-inspect", "credential-rm",
        "policy-add", "policy-validate", "policy-list", "policy-inspect", "policy-rm",
        "policy-disable", "policy-enable", "policy-status", "policy-check", "policy-test", "policy-suggest", "policy-templates", "policy-create", "policy-upgrade",
        "template-list", "template-inspect", "template-update",
    ]
    static let groups: Set<String> = ["system", "config", "image", "runtime", "execution", "operation", "volume",
                                       "registry", "secret", "credential", "policy", "template"]
    /// C13A: Docker's names for the same commands. They are rewritten
    /// before any check, so each behaves exactly as its command.
    public static let aliases: [String: [String]] = ["ps": ["list"], "ls": ["list"], "images": ["image", "list"]]
    public static let subcommandAliases: [String: String] = ["ls": "list"]

    /// `words` with a leading alias, or a group's `ls`, spelled out.
    public static func expandingAliases(_ words: [String]) -> [String] {
        guard let first = words.first else { return words }
        var expanded = aliases[first].map { $0 + words.dropFirst() } ?? words
        if expanded.count >= 2, groups.contains(expanded[0]), let sub = subcommandAliases[expanded[1]],
           verbs.contains("\(expanded[0])-\(sub)") {
            expanded[1] = sub
        }
        return expanded
    }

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
            case "--publish": command.publish.append(try next())
            case "--volume": command.volumes.append(try next())
            case "--mount": command.mounts.append(try next())
            case "--size": command.size = try next()
            case "--username": command.username = try next()
            case "--password-stdin": command.passwordStdin = true
            case "--value-stdin": command.valueStdin = true
            case "--replace": command.replace = true
            case "--transfer-helper": command.transferHelper = try next()
            case "-f", "--file": command.file = try next()
            case "--stop-vms": command.stopVMs = true
            case "--root": command.root = try next()
            case "--registry-leaf-sha256": command.registryLeafSHA256 = try next()
            case "--purge": command.purge = true
            case "--yes": command.yes = true
            case "--template": command.template = try next()
            case "--source": command.source = try next()
            case "--set":
                let pair = try next()
                guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
                    throw CLIUsageError.invalid("--set takes NAME=VALUE")
                }
                command.settings.append(.init(name: String(pair[..<equals]), value: String(pair[pair.index(after: equals)...])))
            case "--credential": command.credential = try next()
            case "--origin": command.origin = try next()
            case "--tls-pin": command.tlsPin = try next()
            case "--allow": command.allow += try next().split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            case "--model": command.models.append(try next())
            case "--field":
                let pair = try next()
                guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
                    throw CLIUsageError.invalid("--field takes NAME=VALUE")
                }
                command.fields.append(.init(name: String(pair[..<equals]), value: String(pair[pair.index(after: equals)...])))
            case "--app-id": command.appId = try next()
            case "--installation-id":
                guard let number = Int(try next()), number > 0 else {
                    throw CLIUsageError.invalid("--installation-id takes the installation's number")
                }
                command.installationId = number
            case "--repo": command.repos.append(try next())
            case "--print": command.printOnly = true
            case "--entrypoint": command.entrypoint = try next()
            case "--no-internet": command.noInternet = true
            case "--internet": command.internet = true
            case "--broker": command.brokers.append(try next())
            case "--host-service": command.hostServices.append(try next())
            case "--domain": command.domains.append(try next())
            case "--secret-env": command.secretEnv.append(try next())
            case "--secret-file": command.secretFile.append(try next())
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
                command.trailing = Array(arguments[(index + 1)...])
                positional += arguments[(index + 1)...]; index = arguments.count; continue
            default:
                // Only the option name is echoed: `--password=…` must not print a value.
                guard !value.hasPrefix("-") else {
                    throw CLIUsageError.invalid("unknown option \(value.split(separator: "=", maxSplits: 1)[0])")
                }
                positional.append(value)
            }
            index += 1
        }
        positional = expandingAliases(positional)
        guard var verb = positional.first else { throw CLIUsageError.noCommand }
        positional.removeFirst()
        if groups.contains(verb) {
            guard let sub = positional.first else { throw CLIUsageError.needsSubcommand(verb) }
            guard verbs.contains(verb + "-" + sub) else { throw CLIUsageError.unknownCommand(verb + " " + sub) }
            verb += "-" + sub
            positional.removeFirst()
        }
        guard verbs.contains(verb) else { throw CLIUsageError.unknownCommand(verb) }
        command.verb = verb
        command.arguments = positional
        let count = positional.count
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw CLIUsageError.invalid(message) }
        }
        switch verb {
        case "create":
            let flags = command.image != nil || command.catalog != nil
            let trailing = command.trailing?.count ?? 0
            try require(command.trailing.map { !$0.isEmpty } ?? true, "-- needs the process arguments after it")
            // W14: a template describes the whole VM; only its parameters,
            // the resources and the confirmation are given here.
            let fromTemplate = count == 1 && command.template != nil && command.file == nil && !flags && command.trailing == nil
            try require((count == 0 && command.file != nil && !flags && command.trailing == nil && command.template == nil)
                         || (count == 1 + trailing && command.file == nil && (command.image != nil) != (command.catalog != nil)
                             && command.template == nil)
                         || fromTemplate,
                         "create -f FILE | create NAME (--image REF | --catalog NAME) [OPTIONS] [-- ARG...] "
                         + "| create NAME --template T [--set NAME=VALUE]...")
            try require(command.template == nil || (command.profile == nil && command.mode == nil && command.publish.isEmpty
                         && command.volumes.isEmpty && command.mounts.isEmpty && command.user == nil && command.workdir == nil
                         && command.environment.isEmpty && command.entrypoint == nil
                         && command.brokers.isEmpty && command.hostServices.isEmpty && command.domains.isEmpty
                         && command.secretEnv.isEmpty && command.secretFile.isEmpty && !command.json),
                        "with --template, only --set, --cpus, --memory, --disk, --internet, --no-internet, --value-stdin, "
                        + "--yes and --timeout apply")
            // W14B: --internet overrides a template's choice; other VMs have
            // the internet unless --no-internet.
            try require(!(command.internet && command.noInternet), "--internet and --no-internet exclude each other")
            try require(!command.internet || command.template != nil,
                        "--internet applies to create --template; other VMs have the internet unless --no-internet")
            // Authority flags are validated here so a usage error is immediate.
            _ = try command.publish.map(FlagSpec.publish)
            _ = try command.volumes.map(FlagSpec.volume)
            _ = try command.mounts.map(FlagSpec.mount)
            _ = try command.brokers.map(FlagSpec.broker)
            _ = try command.hostServices.map(FlagSpec.hostService)
            _ = try command.domains.map(FlagSpec.domain)
            // W19B: a domain grant narrows a VM without the internet (the user, 2026-11-11).
            try require(command.domains.isEmpty || command.noInternet || command.file != nil || command.template != nil,
                        "--domain needs --no-internet: a domain grant lets a VM without the internet reach a host")
            _ = try command.secretEnv.map(FlagSpec.secretEnvironment)
            _ = try command.secretFile.map(FlagSpec.secretFile)
            try require(command.file == nil || (command.user == nil && command.workdir == nil && command.environment.isEmpty
                         && command.entrypoint == nil && !command.noInternet && command.brokers.isEmpty
                         && command.hostServices.isEmpty && command.domains.isEmpty && command.secretEnv.isEmpty
                         && command.secretFile.isEmpty),
                        "process, network and secret flags apply to flag-based creation, not -f FILE")
        case "edit":
            try require(count == 1, "edit VM")
        case "config-validate":
            try require(count == 0 && command.file != nil, "config validate -f FILE")
        case "list", "system-info", "system-check", "system-start", "system-stop", "system-install", "system-uninstall",
             "image-list", "image-prune":
            try require(count == 0, "\(verb.replacingOccurrences(of: "-", with: " ")) takes no argument")
        case "image-pull":
            try require(count == 1, "image pull REFERENCE")
        case "runtime-update":
            try require(count == 1 && command.bundle != nil,
                        "runtime update VM --bundle DIGEST [--rollback]")
        case "events":
            try require(count == 0, "events [--vm VM] [--follow] [--json]")
        case "logs":
            // Neither flag reads the current run's primary process (W09B2).
            try require(count == 1 && !(command.execution != nil && command.serial)
                            && (command.execution != nil || command.serial || command.run == nil),
                        "logs VM [--execution ID [--run ID] | --serial [--run ID]] [--follow] [--json]")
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
        case "operation-inspect":
            try require(count == 1, "operation inspect [--wait] OPERATION")
        case "volume-create":
            try require(count == 1 && command.size != nil, "volume create NAME --size <n>MiB|<n>GiB")
            try require(VolumeSize.parseMiB(command.size ?? "") != nil, "--size takes <n>MiB or <n>GiB, 128 MiB to 1 TiB")
        case "volume-list":
            try require(count == 0, "volume list [--json]")
        case "volume-rm":
            try require(count == 1, "volume rm NAME|ID")
        case "console":
            try require(count == 1, "console [--follow] [--json] VM")
        case "stats":
            try require(count <= 1, "stats [VM] [--follow] [--json]")
        case "registry-login":
            try require(count == 1 && command.username != nil,
                        "registry login REGISTRY --username U [--password-stdin] [--json]")
            try require(CredentialNames.validRegistry(positional[0]),
                        "a registry is a host[:port], without a scheme, path, query or fragment")
            try require((1...1024).contains(command.username?.utf8.count ?? 0), "--username takes 1 to 1024 bytes")
        case "registry-logout":
            try require(count == 1, "registry logout LOGIN_ID (the ID registry login printed)")
        case "policy-add", "policy-validate":
            // B01A2c: broker policies (JSON); the name comes from the file.
            try require(count == 0 && command.file != nil, "policy \(verb.dropFirst(7)) -f FILE")
        case "policy-list", "policy-status", "policy-check":
            try require(count == 0, "policy \(verb.dropFirst(7)) [--json]")
        case "policy-suggest":
            // B01F2: what the broker refused under a policy, and what would allow it.
            try require(count == 1, "policy suggest NAME [--json]")
        case "policy-test":
            // B01F1: a dry run of one request against a stored policy or a draft.
            let usage = "policy test (NAME | -f FILE) METHOD TARGET [--model M] [--field NAME=VALUE]... [--json]"
            try require(count == (command.file == nil ? 3 : 2), usage)
            let method = positional[count - 2], target = positional[count - 1]
            try require((1...16).contains(method.utf8.count) && method.utf8.allSatisfy { (65...90).contains($0) },
                        "METHOD is in capitals, e.g. GET or POST")
            try require(target.hasPrefix("/"), "TARGET is a path, e.g. /v1/models")
            let names = command.models.map { _ in "model" } + command.fields.map(\.name)
            try require(Set(names).count == names.count, "each body field once (--model sets model)")
        case "policy-templates":
            try require(count <= 1, "policy templates [NAME] [--json]")
        case "policy-create":
            // B01B1: a policy rendered from a built-in template.
            try require(count == 1 && command.template != nil,
                        "policy create NAME --template T [--model M]... [--allow G,G] [--credential C] "
                        + "[--origin URL] [--tls-pin SHA256] [--value-stdin] [--replace] [--print] [--json]")
            try require(CredentialNames.validSecret(positional[0]) && positional[0].utf8.count <= 64,
                        "a policy name is 1 to 64 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
            try require(command.credential.map(CredentialNames.validSecret) ?? true,
                        "a credential name is 1 to 128 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
            try require(!command.printOnly || (!command.valueStdin && !command.replace),
                        "--print stores nothing, so it takes no --value-stdin or --replace")
            try require(command.appId.map { (1...64).contains($0.utf8.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } } ?? true,
                        "--app-id takes the GitHub App's ID or client ID")
            try require(command.repos.allSatisfy(CredentialNames.validRepository),
                        "--repo takes OWNER/NAME, such as acme/app")
        case "template-list":
            try require(count == 0, "template list [--json]")
        case "template-inspect":
            try require(count == 1, "template inspect T|FILE [--set NAME=VALUE]... [--json]")
        case "template-update":
            try require(count == 0, "template update [--source URL] [--json]")
        case "policy-upgrade":
            try require(count == 1, "policy upgrade NAME [--yes]")
            try require(CredentialNames.validSecret(positional[0]) && positional[0].utf8.count <= 64,
                        "a policy name is 1 to 64 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
        case "policy-inspect", "policy-rm", "policy-disable", "policy-enable":
            try require(count == 1, "policy \(verb.dropFirst(7)) NAME")
            try require(CredentialNames.validSecret(positional[0]) && positional[0].utf8.count <= 64,
                        "a policy name is 1 to 64 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
        case "credential-set", "credential-inspect", "credential-rm":
            // B01A2b: host-side broker credentials; they never enter a VM.
            try require(count == 1, verb == "credential-set" ? "credential set NAME [--value-stdin] [--json]"
                                                              : "credential \(verb.dropFirst(11)) NAME")
            try require(CredentialNames.validSecret(positional[0]),
                        "a credential name is 1 to 128 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
        case "secret-set", "secret-inspect", "secret-rm":
            try require(count == 1, verb == "secret-set" ? "secret set NAME [--value-stdin] [--json]"
                                                          : "secret \(verb.dropFirst(7)) NAME")
            try require(CredentialNames.validSecret(positional[0]),
                        "a secret name is 1 to 128 of A-Z a-z 0-9 . _ -, starting with a letter or digit")
        case "update":
            try require(count == 1 && command.file != nil, "update VM -f FILE [--wait] (the VM must be stopped)")
        case "cp":
            try require(count == 2, "cp [--replace] [--transfer-helper PATH] [--json] SRC DST (one side VM:/path)")
            _ = try CopySide.pair(positional[0], positional[1])
        default:
            try require(count == 1, "\(verb) VM")
        }
        try require(!command.stopVMs || ["system-stop", "system-install", "system-uninstall"].contains(verb),
                    "--stop-vms applies to system stop, install and uninstall")
        try require(command.root == nil || ["system-install", "system-uninstall"].contains(verb),
                    "--root applies to system install and uninstall")
        try require(command.registryLeafSHA256 == nil || verb == "system-install",
                    "--registry-leaf-sha256 applies to system install")
        try require(!command.purge || verb == "system-uninstall", "--purge applies to system uninstall")
        try require(!command.yes || verb == "system-uninstall" || verb == "policy-upgrade"
                        || (verb == "create" && command.template != nil),
                    "--yes applies to system uninstall, policy upgrade and create --template")
        try require(command.settings.isEmpty || verb == "template-inspect" || (verb == "create" && command.template != nil),
                    "--set applies to create --template and template inspect")
        try require(command.root.map { $0.hasPrefix("/") } ?? true, "--root takes an absolute path")
        try require(command.registryLeafSHA256.map { $0.utf8.count == 64 && $0.utf8.allSatisfy {
                        (48...57).contains($0) || (97...102).contains($0) } } ?? true,
                    "--registry-leaf-sha256 takes 64 lowercase hex digits")
        try require(!command.export || verb == "inspect", "--export applies to inspect")
        try require(!command.rollback || verb == "runtime-update", "--rollback applies to runtime update")
        let creationFlags: [Any?] = [command.image, command.catalog, command.profile, command.mode,
                                     command.cpus, command.memoryMiB, command.diskMiB]
        try require(["create", "run"].contains(verb) || creationFlags.allSatisfy { $0 == nil },
                    "image, profile, mode and resource flags apply to create and run")
        try require(command.mode == nil || verb == "create", "--mode applies to create")
        try require(!(command.interactive || command.terminal) || ["exec", "run"].contains(verb),
                    "-i and -t apply to exec and run")
        try require((command.user == nil && command.workdir == nil && command.environment.isEmpty) || verb == "exec" || verb == "create",
                    "--user, --workdir and --env apply to exec and create")
        try require((command.entrypoint == nil && !command.noInternet && command.brokers.isEmpty && command.hostServices.isEmpty
                      && command.domains.isEmpty && command.secretEnv.isEmpty && command.secretFile.isEmpty) || verb == "create",
                    "--entrypoint, --no-internet, --broker, --host-service, --domain, --secret-env and --secret-file apply to create")
        try require(!command.internet || verb == "create", "--internet applies to create --template")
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
        try require(!command.follow || ["logs", "events", "console", "stats"].contains(verb),
                    "--follow applies to logs, events, console and stats")
        try require((command.publish.isEmpty && command.volumes.isEmpty && command.mounts.isEmpty) || verb == "create",
                    "--publish, --volume and --mount apply to create")
        try require(command.size == nil || verb == "volume-create", "--size applies to volume create")
        try require(verb != "create" || command.file == nil
                        || (command.publish.isEmpty && command.volumes.isEmpty && command.mounts.isEmpty),
                    "authority flags apply to flag-based creation, not -f FILE")
        try require(command.vm == nil || verb == "events", "--vm applies to events")
        try require(command.transferHelper == nil || verb == "cp", "--transfer-helper applies to cp")
        try require(!command.replace || verb == "cp" || verb == "policy-create", "--replace applies to cp and policy create")
        try require(command.template == nil || verb == "policy-create" || verb == "create",
                    "--template applies to create and policy create")
        try require(command.source == nil || verb == "template-update", "--source applies to template update")
        try require((command.credential == nil && command.origin == nil && command.tlsPin == nil
                     && command.allow.isEmpty && !command.printOnly && command.appId == nil
                     && command.installationId == nil && command.repos.isEmpty) || verb == "policy-create",
                    "--credential, --origin, --tls-pin, --allow, --print, --app-id, "
                    + "--installation-id and --repo apply to policy create")
        try require(command.models.isEmpty || verb == "policy-create" || verb == "policy-test",
                    "--model applies to policy create and policy test")
        try require(command.fields.isEmpty || verb == "policy-test", "--field applies to policy test")
        try require((command.username == nil && !command.passwordStdin) || verb == "registry-login",
                    "--username and --password-stdin apply to registry login")
        try require(!command.valueStdin || ["secret-set", "credential-set", "policy-create"].contains(verb)
                        || (verb == "create" && command.template != nil),
                    "--value-stdin applies to secret set, credential set, policy create and create --template")
        return command
    }
}

/// S01C3: what `koala logs` (without --follow) does after reading a page. An
/// ended execution's output can still be on its way into the log spool, so
/// an empty page that is not `complete` means wait, not "no more output".
/// A running execution, or the serial console, prints what is there and stops.
public enum LogsPaging: Equatable, Sendable {
    case next          // read the following page now
    case wait          // the stream is still being ingested: retry shortly
    case done          // everything is printed
    case incomplete    // the wait ran out before the stream completed

    public static func after(
        entries: Int, cursor: Bool, complete: Bool, executionEnded: Bool, waitExpired: Bool
    ) -> LogsPaging {
        if complete { return entries > 0 && cursor ? .next : .done }
        if entries > 0 && cursor { return .next }
        guard executionEnded else { return .done }
        return waitExpired ? .incomplete : .wait
    }
}
