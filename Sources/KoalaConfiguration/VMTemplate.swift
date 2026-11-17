import Foundation
import KoalaSystem
import KoalaCore

/// W14: an agent VM template. One JSON document describes a VM spec, the
/// broker policies and volumes it uses, setup to run in it once it is up,
/// and notes for the user. Parameters are substituted into parsed JSON
/// string values only, so a value can never change the document's shape.
/// Rendering ends in the same spec parser as hand-written input; the
/// policies are returned as requests for the caller to render with the
/// broker's policy templates.
public struct VMTemplate: Sendable {
    /// The only format this koala reads.
    public static let format = 1
    public static let maximumBytes = 65_536
    /// Labels W14 adds to every VM it renders; a template can't set them.
    public static let templateLabel = "koala.dev/template"
    public static let versionLabel = "koala.dev/template-version"
    public static let sourceLabel = "koala.dev/template-source"

    public let name: String
    public let version: Int
    public let description: String
    /// Sorted by name.
    public let parameters: [Parameter]
    /// The document as given.
    public let source: Data
    let body: [String: JSONNode]

    public struct Parameter: Sendable, Equatable {
        public enum Kind: String, Sendable { case string, integer }
        public let name: String
        public let description: String
        public let kind: Kind
        /// `.string` or `.integer`; nil means the parameter must be set.
        public let defaultValue: JSONNode?
    }

    public struct PolicyRequest: Sendable, Equatable {
        public let name: String
        public let template: String
        public let credential: String?
        public let origin: String?
        public let tlsPin: String?
        public let groups: [String]?
        public let models: [String]
    }

    public struct Volume: Sendable, Equatable {
        public let name: String
        public let sizeMiB: Int64
    }

    public struct Command: Sendable, Equatable {
        public let arguments: [String]
        public let user: String?
    }

    public struct Setup: Sendable, Equatable {
        public let ready: Command?
        public let readyTimeoutSeconds: Int
        public let commands: [Command]
        public let restart: Bool
    }

    public struct Overrides: Sendable, Equatable {
        public var vcpus: Int?
        public var memoryMiB: Int?
        public var diskMiB: Int?
        /// W14B: `--internet` (true) or `--no-internet` (false).
        public var internet: Bool?
        public init(vcpus: Int? = nil, memoryMiB: Int? = nil, diskMiB: Int? = nil, internet: Bool? = nil) {
            self.vcpus = vcpus; self.memoryMiB = memoryMiB; self.diskMiB = diskMiB; self.internet = internet
        }
    }

    public struct Rendered: Sendable {
        /// The canonical, validated VM spec.
        public let spec: Data
        public let policies: [PolicyRequest]
        public let volumes: [Volume]
        public let setup: Setup?
        public let notes: [String]
        /// Every parameter's value, as text, by name (with `vm`).
        public let values: [String: String]
        /// W14B: the template's own `network.internet` (true when it has no
        /// `network`), before any override; the plan says when it changed.
        public let templateInternet: Bool
    }

    /// The templates compiled into this binary (`BuiltInVMTemplates.swift`).
    public static let builtIn: [String: VMTemplate] = BuiltInVMTemplates.json.compactMapValues {
        try? parse(Data($0.utf8))
    }

    // MARK: Parsing

    public static func parse(_ data: Data) throws -> VMTemplate {
        guard data.count <= maximumBytes else {
            throw invalid("", "A template is at most \(maximumBytes) bytes.")
        }
        let document: StrictJSONDocument
        do { document = try StrictJSONDocument.parse(data, maximumBytes: maximumBytes, maximumDepth: 32) }
        catch StrictJSONDocumentError.duplicateKey(let pointer) { throw invalid(pointer, "Duplicate key.") }
        catch StrictJSONDocumentError.invalid(let pointer) { throw invalid(pointer, "Not valid JSON.") }
        catch { throw invalid("", "Not valid UTF-8 JSON.") }
        let root = try object(document.root, "", required: ["format", "name", "version", "description", "vm"],
                              optional: ["parameters", "policies", "volumes", "setup", "notes"])
        guard case .integer(let format)? = root["format"], format == Int64(Self.format) else { throw invalid("/format", "The format must be 1.") }
        let name = try string(root["name"], "/name")
        guard matches(name, "^[a-z0-9][a-z0-9._-]{0,63}$") else {
            throw invalid("/name", "A name is 1-64 lower-case letters, digits, '.', '_' or '-'.")
        }
        guard case .integer(let version)? = root["version"], (1...10_000).contains(version) else {
            throw invalid("/version", "The version is an integer from 1 to 10000.")
        }
        let description = try text(root["description"], "/description", maximum: 200)

        var parameters: [Parameter] = []
        if let node = root["parameters"] {
            let entries = try object(node, "/parameters", required: [], optional: nil)
            guard entries.count <= 16 else { throw invalid("/parameters", "At most 16 parameters.") }
            for key in entries.keys.sorted() {
                let p = "/parameters/" + key
                guard matches(key, "^[a-z][a-z0-9-]{0,31}$"), !Self.builtIns.contains(key) else {
                    throw invalid(p, "A parameter name is [a-z][a-z0-9-]{0,31}, and not vm or platform.")
                }
                let entry = try object(entries[key], p, required: ["description"], optional: ["type", "default"])
                let kind: Parameter.Kind
                switch entry["type"] {
                case nil, .string("string")?: kind = .string
                case .string("integer")?: kind = .integer
                default: throw invalid(p + "/type", "The type is string or integer.")
                }
                let value = entry["default"]
                switch (kind, value) {
                case (_, nil): break
                case (.string, .string(let text)?):
                    try checkValue(text, p + "/default")
                    for name in try references(text, p + "/default") where name != "vm" {
                        throw invalid(p + "/default", "A default may refer to {{vm}} only, not {{\(name)}}.")
                    }
                case (.integer, .integer(let number)?):
                    guard (0...Int64(Int32.max)).contains(number) else {
                        throw invalid(p + "/default", "An integer is from 0 to \(Int32.max).")
                    }
                default: throw invalid(p + "/default", "The default must be a \(kind.rawValue).")
                }
                parameters.append(Parameter(name: key, description: try text(entry["description"], p + "/description", maximum: 200),
                                            kind: kind, defaultValue: value))
            }
        }
        let declared = Set(parameters.map(\.name)).union(Self.builtIns)
        for key in ["policies", "volumes", "vm", "setup", "notes"] {
            if let node = root[key] { try checkReferences(node, "/" + key, declared: declared) }
        }
        // The structure is checked here; values are checked again after substitution.
        let vm = try object(root["vm"], "/vm", required: [], optional: nil)
        guard vm["name"] == nil else { throw invalid("/vm/name", "The VM's name comes from koala create, not the template.") }
        if case .object(let labels)? = vm["labels"] {
            for key in [templateLabel, versionLabel, sourceLabel] where labels[key] != nil {
                throw invalid("/vm/labels/" + key, "This label is set by koala.")
            }
        }
        let template = VMTemplate(name: name, version: Int(version), description: description,
                                  parameters: parameters, source: data, body: root)
        _ = try template.parts(root, rendered: false)
        return template
    }

    // MARK: Rendering

    /// Values every template may refer to without declaring them: the VM's
    /// name and (L06G1) the host's guest platform.
    static let builtIns: Set<String> = ["vm", "platform"]

    /// `settings` are `--set NAME=VALUE` pairs, in order; `source` is
    /// `built-in` or `file`.
    public func render(vm: String, settings: [(String, String)], overrides: Overrides = .init(),
                       source: String = "built-in") throws -> Rendered {
        var given: [String: String] = [:]
        for (key, value) in settings {
            guard parameters.contains(where: { $0.name == key }) else {
                let known = parameters.map(\.name).joined(separator: ", ")
                throw ConfigurationError(code: "INVALID_PARAMETER", pointer: key,
                                         message: "\(name) has no parameter \(key)" + (known.isEmpty ? "." : "; it has \(known)."))
            }
            guard given[key] == nil else {
                throw ConfigurationError(code: "INVALID_PARAMETER", pointer: key, message: "\(key) is set twice.")
            }
            given[key] = value
        }
        // L06G1: {{platform}} is this host's guest platform, so one template
        // serves an ARM64 or an x86_64 host.
        var values: [String: JSONNode] = ["vm": .string(vm), "platform": .string(HostPlatform.guest)]
        var missing: [String] = []
        for parameter in parameters {
            if let text = given[parameter.name] {
                switch parameter.kind {
                case .string:
                    do { try Self.checkValue(text, parameter.name) } catch let error as ConfigurationError {
                        throw ConfigurationError(code: "INVALID_PARAMETER", pointer: parameter.name, message: error.message)
                    }
                    values[parameter.name] = .string(text)
                case .integer:
                    guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = Int64(text),
                          (0...Int64(Int32.max)).contains(number) else {
                        throw ConfigurationError(code: "INVALID_PARAMETER", pointer: parameter.name,
                                                 message: "\(parameter.name) is an integer from 0 to \(Int32.max).")
                    }
                    values[parameter.name] = .integer(number)
                }
            } else if case .string(let text)? = parameter.defaultValue {
                values[parameter.name] = .string(Self.substituteText(text, ["vm": .string(vm)]))
            } else if let value = parameter.defaultValue {
                values[parameter.name] = value
            } else {
                missing.append(parameter.name)
            }
        }
        guard missing.isEmpty else {
            throw ConfigurationError(code: "INVALID_PARAMETER", pointer: missing[0],
                                     message: "\(name) needs " + missing.map { "--set \($0)=…" }.joined(separator: ", ") + ".")
        }
        var rendered: [String: JSONNode] = [:]
        for (key, node) in body where ["policies", "volumes", "vm", "setup", "notes"].contains(key) {
            rendered[key] = Self.substitute(node, values)
        }
        let parts = try parts(rendered, rendered: true)

        // The spec: the name, the W14 labels and any resource overrides,
        // then the same parser as `koala create -f`.
        guard case .object(var spec)? = rendered["vm"] else { throw Self.invalid("/vm", "Expected an object.") }
        spec["name"] = .string(vm)
        var labels: [String: JSONNode] = [:]
        if case .object(let given)? = spec["labels"] { labels = given }
        labels[Self.templateLabel] = .string(name)
        labels[Self.versionLabel] = .string(String(version))
        labels[Self.sourceLabel] = .string(source)
        spec["labels"] = .object(labels)
        // W14B: the internet override is applied apart from the resources, so
        // it alone adds no default resources. A missing `network` is the
        // parser's default: internet on, nothing else.
        var templateInternet = true
        if case .object(let network)? = spec["network"], case .bool(let value)? = network["internet"] {
            templateInternet = value
        }
        if let internet = overrides.internet {
            if case .object(var network)? = spec["network"] {
                network["internet"] = .bool(internet)
                spec["network"] = .object(network)
            } else if spec["network"] == nil {
                spec["network"] = .object(["internet": .bool(internet), "allow": .array([]), "publish": .array([])])
            }
        }
        if overrides.vcpus != nil || overrides.memoryMiB != nil || overrides.diskMiB != nil {
            var resources: [String: JSONNode] = [:]
            if case .object(let given)? = spec["resources"] { resources = given }
            if let value = overrides.vcpus { resources["vcpus"] = .integer(Int64(value)) }
            if let value = overrides.memoryMiB { resources["memoryMiB"] = .integer(Int64(value)) }
            if let value = overrides.diskMiB { resources["diskMiB"] = .integer(Int64(value)) }
            for (key, value) in [("vcpus", 1), ("memoryMiB", 512), ("diskMiB", 1024)] where resources[key] == nil {
                resources[key] = .integer(Int64(value))
            }
            spec["resources"] = .object(resources)
        }
        guard case .string(let mode)? = spec["mode"], ["service", "environment"].contains(mode) else {
            throw Self.invalid("/vm/mode", "A template's VM is a service or an environment: koala starts it and leaves it running.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let canonical: Data
        do {
            canonical = try ConfigurationParser.validateVMSpec(try encoder.encode(JSONNode.object(spec))).canonicalData
        } catch let error as ConfigurationError {
            throw ConfigurationError(code: error.code, pointer: "/vm" + error.pointer, message: error.message)
        }

        // Every policy and volume the template makes is used by its VM.
        let decoded = try JSONSerialization.jsonObject(with: canonical) as? [String: Any] ?? [:]
        let grants = ((decoded["network"] as? [String: Any])?["allow"] as? [[String: Any]] ?? [])
            .filter { $0["kind"] as? String == "broker" }.compactMap { $0["policy"] as? String }
        for (index, policy) in parts.policies.enumerated() where !grants.contains(policy.name) {
            throw Self.invalid("/policies/\(index)/name", "No broker grant in the VM uses policy \(policy.name).")
        }
        let mounted = (decoded["volumes"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        for (index, volume) in parts.volumes.enumerated() where !mounted.contains(volume.name) {
            throw Self.invalid("/volumes/\(index)/name", "The VM does not use volume \(volume.name).")
        }
        return Rendered(spec: canonical, policies: parts.policies, volumes: parts.volumes, setup: parts.setup,
                        notes: parts.notes, values: values.mapValues {
                            switch $0 { case .string(let text): text; case .integer(let number): String(number); default: "" }
                        }, templateInternet: templateInternet)
    }

    private struct Parts {
        var policies: [PolicyRequest] = []
        var volumes: [Volume] = []
        var setup: Setup?
        var notes: [String] = []
    }

    /// The policies, volumes, setup and notes, checked. Run on the template,
    /// where a value may still be a reference, and again once rendered.
    private func parts(_ root: [String: JSONNode], rendered: Bool) throws -> Parts {
        func pending(_ node: JSONNode?) -> Bool {
            if !rendered, case .string(let text)? = node { return text.contains("{{") }
            return false
        }
        var parts = Parts()
        let policies = try Self.array(root["policies"], "/policies", maximum: 8)
        for (index, node) in policies.enumerated() {
            let p = "/policies/\(index)"
            let entry = try Self.object(node, p, required: ["name", "template"],
                                        optional: ["credential", "origin", "tlsPin", "groups", "models"])
            func optional(_ key: String) throws -> String? {
                guard entry[key] != nil else { return nil }
                let value = try Self.string(entry[key], p + "/" + key)
                return value.isEmpty ? nil : value
            }
            let groups = try entry["groups"].map { node -> [String] in
                let items = try Self.array(node, p + "/groups", maximum: 16)
                guard !items.isEmpty else { throw Self.invalid(p + "/groups", "Leave groups out for the template's defaults.") }
                return try items.enumerated().map { try Self.string($1, p + "/groups/\($0)") }
            }
            let models = try Self.array(entry["models"], p + "/models", maximum: 16).enumerated()
                .map { try Self.string($1, p + "/models/\($0)") }
            let request = PolicyRequest(name: try Self.string(entry["name"], p + "/name"),
                                        template: try Self.string(entry["template"], p + "/template"),
                                        credential: try optional("credential"), origin: try optional("origin"),
                                        tlsPin: try optional("tlsPin"), groups: groups, models: models)
            guard !parts.policies.contains(where: { $0.name == request.name }) else {
                throw Self.invalid(p + "/name", "Policy \(request.name) is listed twice.")
            }
            parts.policies.append(request)
        }
        for (index, node) in try Self.array(root["volumes"], "/volumes", maximum: 8).enumerated() {
            let p = "/volumes/\(index)"
            let entry = try Self.object(node, p, required: ["name", "size"], optional: [])
            let name = try Self.string(entry["name"], p + "/name")
            guard let size = pending(entry["size"]) ? 128 : Self.sizeMiB(try Self.string(entry["size"], p + "/size")) else {
                throw Self.invalid(p + "/size", "A size is <n>MiB or <n>GiB, from 128 MiB to 1 TiB.")
            }
            guard !parts.volumes.contains(where: { $0.name == name }) else {
                throw Self.invalid(p + "/name", "Volume \(name) is listed twice.")
            }
            parts.volumes.append(Volume(name: name, sizeMiB: size))
        }
        if let node = root["setup"] {
            let setup = try Self.object(node, "/setup", required: [], optional: ["ready", "commands", "restart"])
            var ready: Command?, timeout = 300
            if let node = setup["ready"] {
                let entry = try Self.object(node, "/setup/ready", required: ["command"], optional: ["user", "timeoutSeconds"])
                ready = try Self.command(entry, "/setup/ready")
                if let node = entry["timeoutSeconds"], !pending(node) {
                    guard case .integer(let seconds) = node, (1...1_800).contains(seconds) else {
                        throw Self.invalid("/setup/ready/timeoutSeconds", "From 1 to 1800 seconds.")
                    }
                    timeout = Int(seconds)
                }
            }
            let commands = try Self.array(setup["commands"], "/setup/commands", maximum: 16).enumerated().map { index, node in
                let p = "/setup/commands/\(index)"
                return try Self.command(try Self.object(node, p, required: ["command"], optional: ["user"]), p)
            }
            var restart = false
            if let node = setup["restart"] {
                guard case .bool(let value) = node else { throw Self.invalid("/setup/restart", "Expected true or false.") }
                restart = value
            }
            parts.setup = Setup(ready: ready, readyTimeoutSeconds: timeout, commands: commands, restart: restart)
        }
        parts.notes = try Self.array(root["notes"], "/notes", maximum: 16).enumerated().map { index, node in
            let line = try Self.string(node, "/notes/\(index)")
            // Checked as written: values are bounded, and have no control characters.
            guard rendered || (line.unicodeScalars.count <= 300 && !line.unicodeScalars.contains(where: Self.isControl)) else {
                throw Self.invalid("/notes/\(index)", "A note is one line of at most 300 characters.")
            }
            return line
        }
        return parts
    }

    private static func command(_ entry: [String: JSONNode], _ p: String) throws -> Command {
        let items = try array(entry["command"], p + "/command", maximum: 64)
        let arguments = try items.enumerated().map { try string($1, p + "/command/\($0)") }
        guard let first = arguments.first, !first.isEmpty, arguments.allSatisfy({ $0.utf8.count <= 4_096 }) else {
            throw invalid(p + "/command", "A command is 1-64 arguments, the first not empty, each at most 4096 bytes.")
        }
        let user = try entry["user"].map { try string($0, p + "/user") }
        return Command(arguments: arguments, user: user)
    }

    // MARK: Substitution

    /// `{{name}}` references in a string, in order. A `{{` that does not
    /// start a reference is an error, so templates have no ambiguous text.
    static func references(_ text: String, _ pointer: String) throws -> [String] {
        try segments(text, pointer).compactMap { if case .reference(let name) = $0 { name } else { nil } }
    }

    private enum Segment: Equatable { case literal(String), reference(String) }

    private static func segments(_ text: String, _ pointer: String) throws -> [Segment] {
        var result: [Segment] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            if open.lowerBound > rest.startIndex { result.append(.literal(String(rest[..<open.lowerBound]))) }
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}"),
                  matches(String(after[..<close.lowerBound]), "^[a-z][a-z0-9-]{0,31}$") else {
                throw invalid(pointer, "'{{' must start a reference such as {{vm}}.")
            }
            result.append(.reference(String(after[..<close.lowerBound])))
            rest = after[close.upperBound...]
        }
        if !rest.isEmpty { result.append(.literal(String(rest))) }
        return result
    }

    private static func checkReferences(_ node: JSONNode, _ pointer: String, declared: Set<String>) throws {
        switch node {
        case .string(let text):
            for name in try references(text, pointer) where !declared.contains(name) {
                throw invalid(pointer, "{{\(name)}} is not a parameter of this template.")
            }
        case .array(let items):
            for (index, item) in items.enumerated() { try checkReferences(item, pointer + "/\(index)", declared: declared) }
        case .object(let entries):
            for (key, item) in entries { try checkReferences(item, pointer + "/" + escape(key), declared: declared) }
        default: break
        }
    }

    /// References in string values become their values; keys are never
    /// touched, and substituted text is not scanned again. A string that is
    /// exactly one integer reference becomes that integer.
    private static func substitute(_ node: JSONNode, _ values: [String: JSONNode]) -> JSONNode {
        switch node {
        case .string(let text):
            if let parts = try? segments(text, ""), parts.count == 1, case .reference(let name) = parts[0],
               case .integer(let number)? = values[name] {
                return .integer(number)
            }
            return .string(substituteText(text, values))
        case .array(let items): return .array(items.map { substitute($0, values) })
        case .object(let entries): return .object(entries.mapValues { substitute($0, values) })
        default: return node
        }
    }

    private static func substituteText(_ text: String, _ values: [String: JSONNode]) -> String {
        guard let parts = try? segments(text, "") else { return text }
        return parts.map { part -> String in
            switch part {
            case .literal(let literal): return literal
            case .reference(let name):
                switch values[name] {
                case .string(let value)?: return value
                case .integer(let number)?: return String(number)
                default: return ""
                }
            }
        }.joined()
    }

    // MARK: Helpers

    /// A parameter value: at most 256 bytes, no control characters.
    static func checkValue(_ text: String, _ pointer: String) throws {
        guard text.utf8.count <= 256, !text.unicodeScalars.contains(where: isControl) else {
            throw invalid(pointer, "A value is at most 256 bytes, without control characters.")
        }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
    }

    /// `<n>MiB` or `<n>GiB` (a bare number is MiB), 128 MiB to 1 TiB: the
    /// rule of `koala volume create --size`.
    static func sizeMiB(_ text: String) -> Int64? {
        let lower = text.lowercased()
        let (digits, unit): (Substring, Int64) =
            lower.hasSuffix("gib") ? (lower.dropLast(3), 1024)
            : lower.hasSuffix("mib") ? (lower.dropLast(3), 1)
            : (Substring(lower), 1)
        guard digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = Int64(digits), value > 0,
              value <= Int64.max / unit, (128...(1 << 20)).contains(value * unit) else { return nil }
        return value * unit
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func invalid(_ pointer: String, _ message: String) -> ConfigurationError {
        ConfigurationError(code: "INVALID_TEMPLATE", pointer: pointer, message: message)
    }

    private static func escape(_ key: String) -> String {
        key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    private static func object(_ node: JSONNode?, _ pointer: String, required: Set<String>,
                               optional: Set<String>?) throws -> [String: JSONNode] {
        guard case .object(let entries)? = node else { throw invalid(pointer, "Expected an object.") }
        if let missing = required.filter({ entries[$0] == nil }).sorted().first {
            throw invalid(pointer + "/" + escape(missing), "Required field is missing.")
        }
        if let optional, let unknown = entries.keys.filter({ !required.union(optional).contains($0) }).sorted().first {
            throw invalid(pointer + "/" + escape(unknown), "Unknown field.")
        }
        return entries
    }

    private static func array(_ node: JSONNode?, _ pointer: String, maximum: Int) throws -> [JSONNode] {
        guard let node else { return [] }
        guard case .array(let items) = node else { throw invalid(pointer, "Expected an array.") }
        guard items.count <= maximum else { throw invalid(pointer, "At most \(maximum) entries.") }
        return items
    }

    private static func string(_ node: JSONNode?, _ pointer: String) throws -> String {
        guard case .string(let value)? = node else { throw invalid(pointer, "Expected a string.") }
        return value
    }

    private static func text(_ node: JSONNode?, _ pointer: String, maximum: Int) throws -> String {
        let value = try string(node, pointer)
        guard (1...maximum).contains(value.unicodeScalars.count), !value.unicodeScalars.contains(where: isControl) else {
            throw invalid(pointer, "1-\(maximum) characters, without control characters.")
        }
        return value
    }
}
