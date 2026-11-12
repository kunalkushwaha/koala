import KoalaSystem
import Foundation
import KoalaCore

public enum ConfigurationParser {
    public static let maximumDocumentBytes = 1_048_576
    public static let apiVersion = "koala.dev/v1alpha1"

    public static func validate(_ data: Data) throws -> ValidatedConfiguration {
        let parsed = try parseDocument(data)

        let root = try object(
            parsed.root, pointer: "", required: ["apiVersion", "kind"],
            optional: ["spec", "settings"], code: "INVALID_CONFIGURATION")
        let version = try string(root["apiVersion"], pointer: "/apiVersion", code: "INVALID_CONFIGURATION")
        guard version == apiVersion else {
            throw ConfigurationError(
                code: "UNSUPPORTED_VERSION", pointer: "/apiVersion",
                message: "Supported configuration version is \(apiVersion).")
        }
        let kind = try string(root["kind"], pointer: "/kind", code: "INVALID_CONFIGURATION")
        let decoder = JSONDecoder()
        switch kind {
        case "VirtualMachine":
            try exactKeys(
                root, pointer: "", required: ["apiVersion", "kind", "spec"], optional: [],
                code: "INVALID_CONFIGURATION")
            guard let specNode = root["spec"] else {
                throw ConfigurationError(
                    code: "INVALID_CONFIGURATION", pointer: "/spec",
                    message: "Required field is missing.")
            }
            let validatedSpec = try normalizedAndValidatedVMSpec(
                specNode, pointer: "/spec")
            var normalizedRoot = root
            normalizedRoot["spec"] = validatedSpec.node
            let normalizedData = try canonicalData(.object(normalizedRoot))
            let file = VMConfigurationFile(
                apiVersion: version, kind: kind, spec: validatedSpec.spec)
            return ValidatedConfiguration(
                document: .virtualMachine(file), canonicalData: normalizedData,
                checksStillNeeded: validatedSpec.checks)
        case "DaemonConfiguration":
            try exactKeys(
                root, pointer: "", required: ["apiVersion", "kind", "settings"], optional: [],
                code: "INVALID_CONFIGURATION")
            guard let settings = root["settings"] else {
                throw ConfigurationError(
                    code: "INVALID_CONFIGURATION", pointer: "/settings",
                    message: "Required field is missing.")
            }
            try validateDaemonSettings(settings, pointer: "/settings")
            let file: DaemonConfiguration
            do { file = try decoder.decode(DaemonConfiguration.self, from: parsed.canonicalData) }
            catch { throw decodingFailure(error, code: "INVALID_CONFIGURATION") }
            guard file.settings.logs.perRunMiB <= file.settings.logs.totalMiB else {
                throw ConfigurationError(
                    code: "INVALID_CONFIGURATION", pointer: "/settings/logs/totalMiB",
                    message: "Total log budget must be at least the per-run budget.")
            }
            return ValidatedConfiguration(
                document: .daemon(file), canonicalData: parsed.canonicalData,
                checksStillNeeded: [])
        default:
            throw ConfigurationError(
                code: "UNSUPPORTED_KIND", pointer: "/kind",
                message: "Supported kinds are VirtualMachine and DaemonConfiguration.")
        }
    }

    public static func validateVMSpec(_ data: Data) throws -> ValidatedVMSpec {
        let parsed = try parseDocument(data)
        let validated = try normalizedAndValidatedVMSpec(parsed.root, pointer: "")
        return ValidatedVMSpec(
            spec: validated.spec, canonicalData: validated.canonicalData,
            checksStillNeeded: validated.checks)
    }

    private struct NormalizedVMSpec {
        let node: JSONNode
        let spec: KoalaVMSpec
        let canonicalData: Data
        let checks: [CreationCheck]
    }

    private static func parseDocument(_ data: Data) throws -> StrictJSONDocument {
        do {
            return try StrictJSONDocument.parse(
                data, maximumBytes: maximumDocumentBytes, maximumDepth: 64)
        } catch StrictJSONDocumentError.tooLarge(let limit) {
            throw ConfigurationError(
                code: "DOCUMENT_TOO_LARGE", pointer: "",
                message: "Configuration exceeds the \(limit)-byte limit.")
        } catch StrictJSONDocumentError.invalidUTF8 {
            throw ConfigurationError(
                code: "INVALID_UTF8", pointer: "", message: "Configuration must be UTF-8.")
        } catch StrictJSONDocumentError.duplicateKey(let pointer) {
            throw ConfigurationError(
                code: "DUPLICATE_KEY", pointer: pointer,
                message: "Configuration contains a duplicate object key.")
        } catch StrictJSONDocumentError.invalid(let pointer) {
            throw ConfigurationError(
                code: "INVALID_JSON", pointer: pointer,
                message: "Configuration is not valid JSON.")
        }
    }

    private static func normalizedAndValidatedVMSpec(
        _ node: JSONNode, pointer: String
    ) throws -> NormalizedVMSpec {
        let normalized = normalizedVMSpec(node)
        try validateVMSpec(normalized, pointer: pointer)
        let data = try canonicalData(normalized)
        let spec: KoalaVMSpec
        do { spec = try JSONDecoder().decode(KoalaVMSpec.self, from: data) }
        catch { throw decodingFailure(error, code: "INVALID_SPEC") }
        try validateSemantics(spec, pointer: pointer)
        return NormalizedVMSpec(
            node: normalized, spec: spec, canonicalData: data,
            checks: creationChecks(spec))
    }

    private static func validateDaemonSettings(_ node: JSONNode, pointer: String) throws {
        let settings = try object(
            node, pointer: pointer, required: ["logs", "diskAdmission"], optional: [],
            code: "INVALID_CONFIGURATION")
        let logs = try object(
            settings["logs"], pointer: pointer + "/logs",
            required: ["perRunMiB", "totalMiB", "completedRetentionHours"], optional: [],
            code: "INVALID_CONFIGURATION")
        _ = try integer(logs["perRunMiB"], pointer: pointer + "/logs/perRunMiB", range: 1...Int64.max, code: "INVALID_CONFIGURATION")
        _ = try integer(logs["totalMiB"], pointer: pointer + "/logs/totalMiB", range: 1...Int64.max, code: "INVALID_CONFIGURATION")
        _ = try integer(logs["completedRetentionHours"], pointer: pointer + "/logs/completedRetentionHours", range: 1...Int64.max, code: "INVALID_CONFIGURATION")

        let disk = try object(
            settings["diskAdmission"], pointer: pointer + "/diskAdmission",
            required: ["minimumHostReserveMiB", "hostReservePercent", "jobGrowthHeadroomMiB", "persistentGrowthHeadroomMiB"],
            optional: [], code: "INVALID_CONFIGURATION")
        _ = try integer(disk["minimumHostReserveMiB"], pointer: pointer + "/diskAdmission/minimumHostReserveMiB", range: 256...Int64.max, code: "INVALID_CONFIGURATION")
        _ = try number(disk["hostReservePercent"], pointer: pointer + "/diskAdmission/hostReservePercent", range: 0...50, code: "INVALID_CONFIGURATION")
        _ = try integer(disk["jobGrowthHeadroomMiB"], pointer: pointer + "/diskAdmission/jobGrowthHeadroomMiB", range: 0...Int64.max, code: "INVALID_CONFIGURATION")
        _ = try integer(disk["persistentGrowthHeadroomMiB"], pointer: pointer + "/diskAdmission/persistentGrowthHeadroomMiB", range: 0...Int64.max, code: "INVALID_CONFIGURATION")
    }

    private static func validateVMSpec(_ node: JSONNode, pointer: String) throws {
        let spec = try object(
            node, pointer: pointer,
            required: ["name", "mode", "image"],
            optional: ["profile", "runtime", "resources", "process", "network", "shares", "volumes", "secrets", "labels"], code: "INVALID_SPEC")
        _ = try patternedString(spec["name"], pointer: pointer + "/name", pattern: "^[a-z][a-z0-9-]{0,62}$", maximum: 63)
        _ = try enumString(spec["mode"], pointer: pointer + "/mode", allowed: ["job", "service", "environment"])
        if let profile = spec["profile"] {
            _ = try enumString(profile, pointer: pointer + "/profile", allowed: ["lean", "full"])
        }
        try validateImage(spec["image"], pointer: pointer + "/image")
        if let runtime = spec["runtime"] { try validateRuntime(runtime, pointer: pointer + "/runtime") }
        if let resources = spec["resources"] {
            try validateResources(resources, pointer: pointer + "/resources")
        }
        try validateProcess(spec["process"], pointer: pointer + "/process")
        try validateNetwork(spec["network"], pointer: pointer + "/network")
        try validateShares(spec["shares"], pointer: pointer + "/shares")
        try validateVolumes(spec["volumes"], pointer: pointer + "/volumes")
        try validateSecrets(spec["secrets"], pointer: pointer + "/secrets")
        try validateLabels(spec["labels"], pointer: pointer + "/labels")
    }

    private static func validateImage(_ node: JSONNode?, pointer: String) throws {
        let image = try object(
            node, pointer: pointer, required: ["kind", "reference", "platform"],
            optional: ["digest"], code: "INVALID_SPEC")
        _ = try enumString(image["kind"], pointer: pointer + "/kind", allowed: ["oci", "catalog"])
        _ = try boundedString(image["reference"], pointer: pointer + "/reference", minimum: 1, maximum: 256)
        let platform = try string(image["platform"], pointer: pointer + "/platform", code: "INVALID_SPEC")
        guard platform == HostPlatform.guest else { throw issue(pointer + "/platform", "Only \(HostPlatform.guest) is supported.") }
        if let digest = image["digest"] { _ = try digestString(digest, pointer: pointer + "/digest") }
    }

    private static func validateRuntime(_ node: JSONNode, pointer: String) throws {
        let runtime = try object(
            node, pointer: pointer, required: ["bundleDigest"], optional: [], code: "INVALID_SPEC")
        _ = try digestString(runtime["bundleDigest"], pointer: pointer + "/bundleDigest")
    }

    private static func validateResources(_ node: JSONNode?, pointer: String) throws {
        let resources = try object(
            node, pointer: pointer, required: ["vcpus", "memoryMiB", "diskMiB"], optional: [], code: "INVALID_SPEC")
        _ = try integer(resources["vcpus"], pointer: pointer + "/vcpus", range: 1...32, code: "INVALID_SPEC")
        _ = try integer(resources["memoryMiB"], pointer: pointer + "/memoryMiB", range: 128...131_072, code: "INVALID_SPEC")
        _ = try integer(resources["diskMiB"], pointer: pointer + "/diskMiB", range: 256...1_048_576, code: "INVALID_SPEC")
    }

    private static func validateProcess(_ node: JSONNode?, pointer: String) throws {
        let process = try object(
            node, pointer: pointer, required: [],
            optional: ["entrypoint", "arguments", "environment", "workingDirectory", "user", "terminal", "timeoutSeconds"], code: "INVALID_SPEC")
        if let value = process["entrypoint"] { try stringArray(value, pointer: pointer + "/entrypoint", maximumItems: 64, maximumLength: 4096, minimumLength: 1, rejectNUL: true) }
        if let value = process["arguments"] { try stringArray(value, pointer: pointer + "/arguments", maximumItems: 256, maximumLength: 4096, minimumLength: 1, rejectNUL: true) }
        if let value = process["environment"] {
            let environment = try object(value, pointer: pointer + "/environment", required: [], optional: nil, code: "INVALID_SPEC")
            guard environment.count <= 256 else { throw issue(pointer + "/environment", "Environment has too many entries.") }
            for key in environment.keys.sorted() {
                guard !key.isEmpty, key.utf8.count <= 256,
                      !key.contains("="), !key.contains("\0") else {
                    throw issue(pointer + "/environment/" + escape(key), "Environment key is invalid.")
                }
                let value = try boundedString(environment[key], pointer: pointer + "/environment/" + escape(key), minimum: 0, maximum: 16_384)
                guard !value.contains("\0") else {
                    throw issue(pointer + "/environment/" + escape(key), "Environment value is invalid.")
                }
            }
        }
        if let value = process["workingDirectory"] {
            let parsed = try boundedString(value, pointer: pointer + "/workingDirectory", minimum: 1, maximum: 4096)
            guard !parsed.contains("\0") else { throw issue(pointer + "/workingDirectory", "Working directory is invalid.") }
        }
        if let value = process["user"] {
            let parsed = try boundedString(value, pointer: pointer + "/user", minimum: 1, maximum: 256)
            guard !parsed.contains("\0") else { throw issue(pointer + "/user", "User is invalid.") }
        }
        if let value = process["terminal"] { _ = try boolean(value, pointer: pointer + "/terminal") }
        if let value = process["timeoutSeconds"], value != .null {
            _ = try integer(value, pointer: pointer + "/timeoutSeconds", range: 1...604_800, code: "INVALID_SPEC")
        }
    }

    private static func validateNetwork(_ node: JSONNode?, pointer: String) throws {
        let network = try object(
            node, pointer: pointer, required: ["internet", "allow", "publish"], optional: [], code: "INVALID_SPEC")
        _ = try boolean(network["internet"], pointer: pointer + "/internet")
        let grants = try array(network["allow"], pointer: pointer + "/allow", maximum: 128)
        var brokerNames = Set<String>()
        var domainNames = Set<String>(), domainPairs = 0
        for (index, value) in grants.enumerated() {
            let itemPointer = pointer + "/allow/\(index)"
            guard case .object(let untyped) = value, case .string(let kind)? = untyped["kind"] else {
                throw issue(itemPointer + "/kind", "Network grant kind is required.")
            }
            if kind == "broker" {
                let name = try validateBrokerGrant(value, pointer: itemPointer)
                guard brokerNames.insert(name.lowercased()).inserted else {
                    throw issue(itemPointer + "/name", "Broker grant name is duplicated.")
                }
                guard brokerNames.count <= 8 else { throw issue(itemPointer, "At most 8 broker grants.") }
                continue
            }
            if kind == "domain" {
                // W19B: TCP to named hosts, only with the internet off (the user, 2026-11-11).
                let grant = try object(value, pointer: itemPointer, required: ["kind", "name", "ports"], optional: [],
                                       code: "INVALID_SPEC")
                let name = try boundedString(grant["name"], pointer: itemPointer + "/name", minimum: 1, maximum: 255)
                guard DomainName.isValidGrant(name) else {
                    throw issue(itemPointer + "/name", "A domain grant names a host in lowercase (pypi.org), or *.suffix.")
                }
                // W19B F1: koala-net's public-suffix rule, before anything is created.
                if let problem = DomainName.publicSuffixProblem(name) {
                    throw issue(itemPointer + "/name",
                                "A domain grant can't be or cover a public suffix (\(name) \(problem)); grant a host under it.")
                }
                guard case .bool(false)? = network["internet"] else {
                    throw issue(itemPointer, "A domain grant needs \"internet\": false.")
                }
                guard domainNames.insert(name).inserted else { throw issue(itemPointer + "/name", "Domain grant is duplicated.") }
                guard domainNames.count <= DomainName.maximumGrants else {
                    throw issue(itemPointer, "At most \(DomainName.maximumGrants) domain grants.")
                }
                let ports = try array(grant["ports"], pointer: itemPointer + "/ports", minimum: 1, maximum: 64)
                var seen = Set<Int64>()
                for (portIndex, port) in ports.enumerated() {
                    let value = try integer(port, pointer: itemPointer + "/ports/\(portIndex)", range: 1...65_535, code: "INVALID_SPEC")
                    guard seen.insert(value).inserted else { throw issue(itemPointer + "/ports/\(portIndex)", "Port is duplicated.") }
                }
                domainPairs += ports.count
                guard domainPairs <= DomainName.maximumPairs else {
                    throw issue(itemPointer + "/ports", "At most \(DomainName.maximumPairs) domain and port pairs.")
                }
                continue
            }
            let grant: [String: JSONNode]
            switch kind {
            case "host-service":
                grant = try object(value, pointer: itemPointer, required: ["kind", "address", "protocol", "ports"], optional: [], code: "INVALID_SPEC")
                _ = try boundedString(grant["address"], pointer: itemPointer + "/address", minimum: 1, maximum: 256)
            case "lan":
                grant = try object(value, pointer: itemPointer, required: ["kind", "cidr", "protocol", "ports"], optional: [], code: "INVALID_SPEC")
                _ = try boundedString(grant["cidr"], pointer: itemPointer + "/cidr", minimum: 1, maximum: 256)
            default:
                throw issue(itemPointer + "/kind", "Unsupported network grant kind.")
            }
            _ = try enumString(grant["protocol"], pointer: itemPointer + "/protocol", allowed: ["tcp", "udp"])
            let ports = try array(grant["ports"], pointer: itemPointer + "/ports", minimum: 1, maximum: 64)
            var seen = Set<Int64>()
            for (portIndex, port) in ports.enumerated() {
                let value = try integer(port, pointer: itemPointer + "/ports/\(portIndex)", range: 1...65_535, code: "INVALID_SPEC")
                guard seen.insert(value).inserted else { throw issue(itemPointer + "/ports/\(portIndex)", "Port is duplicated.") }
            }
        }
        let published = try array(network["publish"], pointer: pointer + "/publish", maximum: 64)
        var binds: [(protocolName: String, address: String, port: Int64, index: Int)] = []
        for (index, value) in published.enumerated() {
            let itemPointer = pointer + "/publish/\(index)"
            let item = try object(value, pointer: itemPointer, required: ["protocol", "hostPort", "guestPort"],
                                  optional: ["hostAddress", "scope"], code: "INVALID_SPEC")
            let protocolName = try enumString(item["protocol"], pointer: itemPointer + "/protocol", allowed: ["tcp", "udp"])
            let scope = try item["scope"].map {
                try enumString($0, pointer: itemPointer + "/scope", allowed: ["loopback", "lan"])
            } ?? "loopback"
            let address = try item["hostAddress"].map {
                try boundedString($0, pointer: itemPointer + "/hostAddress", minimum: 1, maximum: 45)
            } ?? "127.0.0.1"
            try validateBindAddress(address, scope: scope, pointer: itemPointer + "/hostAddress")
            let hostPort = try integer(item["hostPort"], pointer: itemPointer + "/hostPort", range: 0...65_535, code: "INVALID_SPEC")
            _ = try integer(item["guestPort"], pointer: itemPointer + "/guestPort", range: 1...65_535, code: "INVALID_SPEC")
            if hostPort != 0, let earlier = binds.first(where: {
                $0.protocolName == protocolName && $0.port == hostPort
                    && ($0.address == address || (address != "::1" && $0.address != "::1"
                        && ($0.address == "0.0.0.0" || address == "0.0.0.0")))
            }) {
                throw issue(itemPointer, "Publication overlaps /network/publish/\(earlier.index) on the same host port.")
            }
            binds.append((protocolName, address, hostPort, index))
        }
    }

    /// B01A2: `{"kind":"broker","name":N,"policy":P,"limits":{…}}`. Names
    /// follow koala-broker's rule; limits use its keys and ranges. Whether
    /// limits only tighten the policy is the broker's check at attach.
    static let brokerLimitRanges: [String: ClosedRange<Int64>] = [
        "requestsPerMinute": 1...6000, "concurrency": 1...64, "responseMiB": 1...1024,
        "timeoutSeconds": 1...3600, "idleSeconds": 1...3600,
    ]

    public static func validBrokerName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let alnum: (UInt8) -> Bool = { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) }
        return (1...64).contains(bytes.count) && alnum(bytes[0])
            && bytes.allSatisfy { alnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f }
    }

    private static func validateBrokerGrant(_ value: JSONNode, pointer: String) throws -> String {
        let grant = try object(value, pointer: pointer, required: ["kind", "name", "policy"], optional: ["limits"],
                               code: "INVALID_SPEC")
        let name = try boundedString(grant["name"], pointer: pointer + "/name", minimum: 1, maximum: 64)
        guard validBrokerName(name) else {
            throw issue(pointer + "/name", "Broker grant names are 1-64 of A-Z a-z 0-9 . _ - and start with a letter or digit.")
        }
        let policy = try boundedString(grant["policy"], pointer: pointer + "/policy", minimum: 1, maximum: 64)
        guard validBrokerName(policy) else { throw issue(pointer + "/policy", "Invalid broker policy name.") }
        if let limits = grant["limits"] {
            guard case .object(let fields) = limits else { throw issue(pointer + "/limits", "Limits must be an object.") }
            for (key, node) in fields {
                guard let range = brokerLimitRanges[key] else {
                    throw issue(pointer + "/limits/\(key)", "Unknown broker limit.")
                }
                _ = try integer(node, pointer: pointer + "/limits/\(key)", range: range, code: "INVALID_SPEC")
            }
        }
        return name
    }

    /// S01B1: a bind address is a numeric literal. Loopback scope takes
    /// 127.0.0.0/8 or ::1; any other address (including 0.0.0.0) must say
    /// `scope: lan`, and link-local, multicast and reserved addresses are
    /// never bindable. No name resolution decides bind authority.
    private static func validateBindAddress(_ address: String, scope: String, pointer: String) throws {
        if address == "::1" {
            guard scope == "loopback" else { throw issue(pointer, "::1 is loopback; use scope loopback.") }
            return
        }
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  part == "0" || part.first != "0", let value = Int(part), value <= 255 else { return nil }
            return value
        }
        guard parts.count == 4, octets.count == 4 else {
            throw issue(pointer, "Host address must be a dotted-quad IPv4 literal or ::1.")
        }
        switch scope {
        case "loopback":
            guard octets[0] == 127 else {
                throw issue(pointer, "A non-loopback host address requires scope lan.")
            }
        default:
            if address == "0.0.0.0" { return }
            guard octets[0] != 127 else { throw issue(pointer, "Loopback addresses use scope loopback.") }
            guard octets[0] != 0, octets[0] < 224, !(octets[0] == 169 && octets[1] == 254) else {
                throw issue(pointer, "Host address is not a bindable unicast address.")
            }
        }
    }

    private static func validateShares(_ node: JSONNode?, pointer: String) throws {
        for (index, value) in try array(node, pointer: pointer, maximum: 32).enumerated() {
            let p = pointer + "/\(index)"
            let item = try object(value, pointer: p, required: ["source", "destination", "readOnly"], optional: [], code: "INVALID_SPEC")
            _ = try string(item["source"], pointer: p + "/source", code: "INVALID_SPEC")
            _ = try string(item["destination"], pointer: p + "/destination", code: "INVALID_SPEC")
            _ = try boolean(item["readOnly"], pointer: p + "/readOnly")
        }
    }

    private static func validateVolumes(_ node: JSONNode?, pointer: String) throws {
        for (index, value) in try array(node, pointer: pointer, maximum: 32).enumerated() {
            let p = pointer + "/\(index)"
            let item = try object(value, pointer: p, required: ["name", "destination", "readOnly"], optional: [], code: "INVALID_SPEC")
            _ = try patternedString(item["name"], pointer: p + "/name", pattern: "^[a-z][a-z0-9-]{0,62}$", maximum: 63)
            _ = try string(item["destination"], pointer: p + "/destination", code: "INVALID_SPEC")
            _ = try boolean(item["readOnly"], pointer: p + "/readOnly")
        }
    }

    private static func validateSecrets(_ node: JSONNode?, pointer: String) throws {
        for (index, value) in try array(node, pointer: pointer, maximum: 32).enumerated() {
            let p = pointer + "/\(index)"
            guard case .object(let untyped) = value else {
                throw issue(p, "Expected an object.")
            }
            let secretFields: Set<String> = ["name", "destination", "variable", "mode"]
            if let unknown = untyped.keys.filter({ !secretFields.contains($0) }).sorted().first {
                throw issue(p + "/" + escape(unknown), "Unknown field.")
            }
            guard case .string(let mode)? = untyped["mode"] else {
                throw issue(p + "/mode", "Secret mode is required.")
            }
            let item: [String: JSONNode]
            switch mode {
            case "file":
                item = try object(value, pointer: p, required: ["name", "destination", "mode"], optional: [], code: "INVALID_SPEC")
                _ = try string(item["destination"], pointer: p + "/destination", code: "INVALID_SPEC")
            case "environment":
                item = try object(value, pointer: p, required: ["name", "variable", "mode"], optional: [], code: "INVALID_SPEC")
                _ = try patternedString(
                    item["variable"], pointer: p + "/variable",
                    pattern: "^[A-Za-z_][A-Za-z0-9_]*$", maximum: maximumDocumentBytes)
            default:
                throw issue(p + "/mode", "Unsupported secret mode.")
            }
            _ = try patternedString(item["name"], pointer: p + "/name", pattern: "^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$", maximum: 128)
        }
    }

    private static func validateLabels(_ node: JSONNode?, pointer: String) throws {
        let labels = try object(node, pointer: pointer, required: [], optional: nil, code: "INVALID_SPEC")
        guard labels.count <= 64 else { throw issue(pointer, "Labels have too many entries.") }
        for key in labels.keys.sorted() {
            guard key.range(of: "^[a-zA-Z0-9./_-]{1,128}$", options: .regularExpression) != nil else {
                throw issue(pointer + "/" + escape(key), "Label name is invalid.")
            }
            _ = try boundedString(labels[key], pointer: pointer + "/" + escape(key), minimum: 0, maximum: 256)
        }
    }

    private static func validateSemantics(_ spec: KoalaVMSpec, pointer: String) throws {
        if let directory = spec.process.workingDirectory {
            try normalizedAbsolutePath(directory, pointer: pointer + "/process/workingDirectory")
        }
        if spec.mode != .environment,
           spec.process.entrypoint == [], spec.process.arguments == [] {
            throw issue(pointer + "/process", "Job and service commands cannot be explicitly empty.")
        }

        var mountDestinations: [(String, String)] = []
        for (index, share) in spec.shares.enumerated() {
            try normalizedAbsolutePath(share.source, pointer: pointer + "/shares/\(index)/source")
            try normalizedAbsolutePath(share.destination, pointer: pointer + "/shares/\(index)/destination")
            mountDestinations.append((share.destination, pointer + "/shares/\(index)/destination"))
        }
        for (index, volume) in spec.volumes.enumerated() {
            try normalizedAbsolutePath(volume.destination, pointer: pointer + "/volumes/\(index)/destination")
            try availableMountDestination(
                volume.destination,
                pointer: pointer + "/volumes/\(index)/destination")
            mountDestinations.append((volume.destination, pointer + "/volumes/\(index)/destination"))
        }
        var secretDestinations = Set<String>()
        var secretVariables = Set<String>()
        let processVariables = Set((spec.process.environment ?? [:]).keys)
        for (index, secret) in spec.secrets.enumerated() {
            let name: String
            switch secret {
            case .file(let value, _), .environment(let value, _): name = value
            }
            // The Keychain store cannot hold every schema-valid name (W06A).
            guard GuestSecretRules.validName(name) else {
                throw issue(pointer + "/secrets/\(index)/name", "Secret name is not storable.")
            }
            switch secret {
            case .file(_, let destination):
                try normalizedAbsolutePath(destination, pointer: pointer + "/secrets/\(index)/destination")
                guard GuestSecretRules.validDestination(destination) else {
                    throw issue(pointer + "/secrets/\(index)/destination",
                                "Secret destination is reserved or invalid.")
                }
                guard secretDestinations.insert(destination).inserted else {
                    throw issue(pointer + "/secrets/\(index)/destination", "Secret destination is duplicated.")
                }
                mountDestinations.append((destination, pointer + "/secrets/\(index)/destination"))
            case .environment(_, let variable):
                guard GuestSecretRules.validVariable(variable),
                      !processVariables.contains(variable) else {
                    throw issue(pointer + "/secrets/\(index)/variable",
                                "Secret variable is reserved or already set by the process.")
                }
                guard secretVariables.insert(variable).inserted else {
                    throw issue(pointer + "/secrets/\(index)/variable", "Secret variable is duplicated.")
                }
            }
        }
        for index in mountDestinations.indices {
            for other in mountDestinations.indices where other < index {
                if overlaps(mountDestinations[index].0, mountDestinations[other].0) {
                    throw issue(mountDestinations[index].1, "Guest destinations overlap.")
                }
            }
        }
    }

    private static func creationChecks(_ spec: KoalaVMSpec) -> [CreationCheck] {
        var checks: [CreationCheck] = [.imageAndProfileCompatibility]
        if spec.runtime != nil { checks.append(.runtimeBundleCompatibility) }
        if !spec.shares.isEmpty { checks.append(.hostShareAuthorization) }
        if !spec.volumes.isEmpty { checks.append(.namedVolumeAvailability) }
        if !spec.secrets.isEmpty { checks.append(.namedSecretAvailability) }
        return checks
    }

    private static func normalizedVMSpec(_ node: JSONNode) -> JSONNode {
        guard case .object(var spec) = node else { return node }

        if spec["profile"] == nil,
           case .object(let image)? = spec["image"],
           image["kind"] == .string("oci") {
            spec["profile"] = .string("lean")
        }
        if spec["resources"] == nil, case .string(let profile)? = spec["profile"] {
            switch profile {
            case "lean":
                spec["resources"] = resources(vcpus: 1, memoryMiB: 256, diskMiB: 1024)
            case "full":
                spec["resources"] = resources(vcpus: 2, memoryMiB: 1024, diskMiB: 8192)
            default:
                break
            }
        }
        if spec["process"] == nil { spec["process"] = .object([:]) }
        if spec["network"] == nil {
            spec["network"] = .object([
                "internet": .bool(true), "allow": .array([]), "publish": .array([]),
            ])
        } else if case .object(var network)? = spec["network"] {
            if network["internet"] == nil { network["internet"] = .bool(true) }
            if network["allow"] == nil { network["allow"] = .array([]) }
            if network["publish"] == nil { network["publish"] = .array([]) }
            if case .array(let entries)? = network["publish"] {
                network["publish"] = .array(entries.map { entry in
                    guard case .object(var item) = entry else { return entry }
                    if item["hostAddress"] == nil { item["hostAddress"] = .string("127.0.0.1") }
                    if item["scope"] == nil { item["scope"] = .string("loopback") }
                    return .object(item)
                })
            }
            spec["network"] = .object(network)
        }
        if spec["shares"] == nil { spec["shares"] = .array([]) }
        if spec["volumes"] == nil { spec["volumes"] = .array([]) }
        if spec["secrets"] == nil { spec["secrets"] = .array([]) }
        if spec["labels"] == nil { spec["labels"] = .object([:]) }
        return .object(spec)
    }

    private static func resources(vcpus: Int64, memoryMiB: Int64, diskMiB: Int64) -> JSONNode {
        .object([
            "vcpus": .integer(vcpus),
            "memoryMiB": .integer(memoryMiB),
            "diskMiB": .integer(diskMiB),
        ])
    }

    private static func canonicalData(_ node: JSONNode) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(node)
    }

    private static func normalizedAbsolutePath(_ path: String, pointer: String) throws {
        guard path.hasPrefix("/"), !path.contains("\0"), path == "/" || !path.hasSuffix("/") else {
            throw issue(pointer, "Path must be canonical and absolute.")
        }
        if path == "/" { return }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.first == "", components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw issue(pointer, "Path must be canonical and absolute.")
        }
    }

    private static func overlaps(_ first: String, _ second: String) -> Bool {
        first == second || first.hasPrefix(second == "/" ? "/" : second + "/")
            || second.hasPrefix(first == "/" ? "/" : first + "/")
    }

    private static func availableMountDestination(
        _ path: String, pointer: String
    ) throws {
        let reserved = [
            "/proc", "/sys", "/dev", "/run/koala-control",
            "/var/lib/koala/executions", "/mnt/koala-host",
        ]
        guard path != "/", !reserved.contains(where: { overlaps(path, $0) }) else {
            throw issue(pointer, "Guest destination shadows a reserved mount.")
        }
    }

    private static func object(
        _ node: JSONNode?, pointer: String, required: Set<String>, optional: Set<String>?,
        code: String
    ) throws -> [String: JSONNode] {
        guard case .object(let value)? = node else {
            throw ConfigurationError(code: code, pointer: pointer, message: "Expected an object.")
        }
        try exactKeys(value, pointer: pointer, required: required, optional: optional, code: code)
        return value
    }

    private static func exactKeys(
        _ value: [String: JSONNode], pointer: String, required: Set<String>, optional: Set<String>?,
        code: String
    ) throws {
        if let missing = required.filter({ value[$0] == nil }).sorted().first {
            throw ConfigurationError(code: code, pointer: pointer + "/" + escape(missing), message: "Required field is missing.")
        }
        if let optional {
            let allowed = required.union(optional)
            if let unknown = value.keys.filter({ !allowed.contains($0) }).sorted().first {
                throw ConfigurationError(code: code, pointer: pointer + "/" + escape(unknown), message: "Unknown field.")
            }
        }
    }

    private static func string(_ node: JSONNode?, pointer: String, code: String) throws -> String {
        guard case .string(let value)? = node else {
            throw ConfigurationError(code: code, pointer: pointer, message: "Expected a string.")
        }
        return value
    }

    private static func boundedString(
        _ node: JSONNode?, pointer: String, minimum: Int, maximum: Int
    ) throws -> String {
        let value = try string(node, pointer: pointer, code: "INVALID_SPEC")
        let length = value.unicodeScalars.count
        guard length >= minimum, length <= maximum else {
            throw issue(pointer, "String length is outside the supported range.")
        }
        return value
    }

    private static func patternedString(
        _ node: JSONNode?, pointer: String, pattern: String, maximum: Int
    ) throws -> String {
        let value = try boundedString(node, pointer: pointer, minimum: 1, maximum: maximum)
        guard let match = value.range(of: pattern, options: .regularExpression),
              match.lowerBound == value.startIndex, match.upperBound == value.endIndex else {
            throw issue(pointer, "String format is invalid.")
        }
        return value
    }

    private static func enumString(
        _ node: JSONNode?, pointer: String, allowed: Set<String>
    ) throws -> String {
        let value = try string(node, pointer: pointer, code: "INVALID_SPEC")
        guard allowed.contains(value) else { throw issue(pointer, "Value is not supported.") }
        return value
    }

    private static func digestString(_ node: JSONNode?, pointer: String) throws -> String {
        try patternedString(node, pointer: pointer, pattern: "^sha256:[0-9a-f]{64}$", maximum: 71)
    }

    private static func integer(
        _ node: JSONNode?, pointer: String, range: ClosedRange<Int64>, code: String
    ) throws -> Int64 {
        let value: Int64?
        switch node {
        case .integer(let item)?:
            value = item
        case .number(let item)?:
            value = item.isFinite && item.rounded(.towardZero) == item
                ? Int64(exactly: item) : nil
        default:
            value = nil
        }
        guard let value, range.contains(value) else {
            throw ConfigurationError(code: code, pointer: pointer, message: "Expected an integer in the supported range.")
        }
        return value
    }

    private static func number(
        _ node: JSONNode?, pointer: String, range: ClosedRange<Double>, code: String
    ) throws -> Double {
        let value: Double
        switch node {
        case .integer(let item)?: value = Double(item)
        case .number(let item)?: value = item
        default: throw ConfigurationError(code: code, pointer: pointer, message: "Expected a number.")
        }
        guard value.isFinite, range.contains(value) else {
            throw ConfigurationError(code: code, pointer: pointer, message: "Number is outside the supported range.")
        }
        return value
    }

    private static func boolean(_ node: JSONNode?, pointer: String) throws -> Bool {
        guard case .bool(let value)? = node else { throw issue(pointer, "Expected a boolean.") }
        return value
    }

    private static func array(
        _ node: JSONNode?, pointer: String, minimum: Int = 0, maximum: Int
    ) throws -> [JSONNode] {
        guard case .array(let value)? = node, value.count >= minimum, value.count <= maximum else {
            throw issue(pointer, "Expected an array within the supported item limit.")
        }
        return value
    }

    private static func stringArray(
        _ node: JSONNode, pointer: String, maximumItems: Int, maximumLength: Int,
        minimumLength: Int = 0, rejectNUL: Bool = false
    ) throws {
        for (index, value) in try array(node, pointer: pointer, maximum: maximumItems).enumerated() {
            let parsed = try boundedString(
                value, pointer: pointer + "/\(index)",
                minimum: minimumLength, maximum: maximumLength)
            if rejectNUL, parsed.contains("\0") {
                throw issue(pointer + "/\(index)", "String contains NUL.")
            }
        }
    }

    private static func decodingFailure(_ error: Error, code: String) -> ConfigurationError {
        ConfigurationError(code: code, pointer: "", message: "Configuration shape is invalid.")
    }

    private static func issue(_ pointer: String, _ message: String) -> ConfigurationError {
        ConfigurationError(code: "INVALID_SPEC", pointer: pointer, message: message)
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }
}
