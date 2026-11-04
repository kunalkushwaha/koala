import Foundation
import KoalaSystem

/// A broker policy (B01A1): one upstream origin, one auth scheme, allowlisted
/// rules and headers, body limits and per-VM budgets. Parsed strictly from
/// JSON; unknown fields fail.
public struct BrokerPolicy: Equatable, Sendable {
    public enum Scheme: Equatable, Sendable {
        case none
        case bearer
        case header(String)
        case basic
        case query(String)
        /// B01B2: in the URL path, at each rule's `PREFIX{credential}` segment (Telegram).
        case path
        /// B01B2: `Authorization: TYPE KEY`, for types other than Bearer and Basic (Discord's `Bot`).
        case authorization(String)
        /// B01C1: the credential is a GitHub App's private key; requests carry
        /// `Authorization: Bearer` and an installation token minted from it.
        case githubApp(GitHubApp)
        /// C28A: a v2 policy with keys; `additions` says where they go.
        case configured
    }

    /// C28A: one part of an added value.
    public enum ValuePart: Equatable, Sendable {
        case literal(String)
        case key(String)
        /// `{key:NAME|base64}` (Basic authentication's `user:password`).
        case keyBase64(String)
        /// C28B: `{mint:NAME}`, that minter's current token.
        case mint(String)
    }

    /// C28B: a token minter. Its kind's code signs and speaks the protocol's
    /// fixed shape; the policy gives the endpoint, headers and answer fields.
    public struct Minter: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case githubApp(GitHubApp)
        }
        public let kind: Kind
        /// The key it signs with, a name in `keys`; never sent.
        public let key: String
        public let method: String
        /// After the origin's path prefix, with the placeholders filled.
        public let path: String
        /// Fixed values, lowercase names.
        public let headers: [String: String]
        public let status: Int
        public let tokenField: String
        public let expiresField: String
        /// Path prefixes ("/app") a VM's request may never start with.
        public let reserved: [String]
    }

    /// C28A: a header or query parameter the broker adds to every request.
    public struct Addition: Equatable, Sendable {
        public enum Place: Equatable, Sendable {
            case header(String)
            case query(String)
        }
        public let place: Place
        public let value: [ValuePart]

        public var keyNames: [String] {
            value.compactMap {
                switch $0 {
                case .key(let name), .keyBase64(let name): name
                case .literal, .mint: nil
                }
            }
        }

        /// C28B: the minters whose tokens this value sends.
        public var mintNames: [String] {
            value.compactMap { if case .mint(let name) = $0 { name } else { nil } }
        }

        /// The value with the keys filled in; nil if one is missing.
        public func render(_ keys: [String: [UInt8]]) -> [UInt8]? {
            var result: [UInt8] = []
            for part in value {
                switch part {
                case .literal(let text): result += Array(text.utf8)
                case .key(let name):
                    guard let key = keys[name] else { return nil }
                    result += key
                case .keyBase64(let name):
                    guard let key = keys[name] else { return nil }
                    result += Array(Data(key).base64EncodedString().utf8)
                case .mint(let name):
                    guard let token = keys[mintedKey(name)] else { return nil }
                    result += token
                }
            }
            return result
        }

        /// As written in a v2 file.
        public var template: String {
            value.map {
                switch $0 {
                case .literal(let text): text
                case .key(let name): "{key:\(name)}"
                case .keyBase64(let name): "{key:\(name)|base64}"
                case .mint(let name): "{mint:\(name)}"
                }
            }.joined()
        }
    }

    /// B01C1: the App and installation a `github-app` policy mints tokens for.
    public struct GitHubApp: Equatable, Sendable {
        public let appId: String
        public let installationId: Int
        /// Nil: every repository of the installation.
        public let repositories: [String]?
        /// Nil: the installation's permissions.
        public let permissions: [String: String]?
    }

    public struct Origin: Equatable, Sendable {
        public let scheme: String  // "https", or "http" for loopback hosts only
        public let host: String
        public let port: Int?
        /// C27: "" or a fixed prefix such as "/api", put before every matched path.
        public let path: String
        public init(scheme: String, host: String, port: Int?, path: String = "") {
            self.scheme = scheme
            self.host = host
            self.port = port
            self.path = path
        }
        public var text: String {
            "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)" + (port.map { ":\($0)" } ?? "") + path
        }
        /// This computer: the only place a key may go over plain http.
        public var isLoopback: Bool { ["127.0.0.1", "localhost", "::1"].contains(host) }
    }

    public struct Rule: Equatable, Sendable {
        public let method: String
        public let path: String              // the template, as written
        public let segments: [Segment]
        public let params: [String: Set<String>]
        public let query: Set<String>
    }

    public enum Segment: Equatable, Sendable {
        case literal(String)
        case parameter(String)
        /// B01B2: `PREFIX{credential}` (v1, the key `main`) or C28A's
        /// `PREFIX{key:NAME}`: where the key goes in the path.
        case credential(prefix: String, key: String)
        /// B01C1: `{name*}`, the last segment: one or more segments.
        case tail(String)
    }

    public struct Limits: Equatable, Sendable {
        public var requestsPerMinute: Int
        public var concurrency: Int
        public var responseMiB: Int
        public var timeoutSeconds: Int
        public var idleSeconds: Int

        static let keys: Set<String> = ["requestsPerMinute", "concurrency", "responseMiB", "timeoutSeconds", "idleSeconds"]
        static let ranges: [String: ClosedRange<Int>] = [
            "requestsPerMinute": 1...6000, "concurrency": 1...64, "responseMiB": 1...1024,
            "timeoutSeconds": 1...3600, "idleSeconds": 1...3600,
        ]

        func value(_ key: String) -> Int {
            switch key {
            case "requestsPerMinute": requestsPerMinute
            case "concurrency": concurrency
            case "responseMiB": responseMiB
            case "timeoutSeconds": timeoutSeconds
            default: idleSeconds
            }
        }

        mutating func set(_ key: String, _ value: Int) {
            switch key {
            case "requestsPerMinute": requestsPerMinute = value
            case "concurrency": concurrency = value
            case "responseMiB": responseMiB = value
            case "timeoutSeconds": timeoutSeconds = value
            default: idleSeconds = value
            }
        }

        /// A grant may only lower a policy's limits.
        public func tightened(by object: Any?) throws -> Limits {
            guard let object else { return self }
            guard let fields = object as? [String: Any] else { throw PolicyError("limits: an object") }
            var result = self
            for (key, raw) in fields.sorted(by: { $0.key < $1.key }) {  // S02A2C: one error per document
                guard Self.keys.contains(key) else { throw PolicyError("limits: unknown field \(key)") }
                guard let number = jsonInteger(raw), Self.ranges[key]!.contains(number) else {
                    throw PolicyError("limits.\(key): out of range")
                }
                guard number <= value(key) else { throw PolicyError("limits.\(key): may only tighten the policy") }
                result.set(key, number)
            }
            return result
        }
    }

    /// 1 or 2, as the file says; both give the same enforcement model.
    public let version: Int
    public let name: String
    public let origin: Origin
    public let pinSHA256: [UInt8]?
    /// C28A: a keyless http:// origin that isn't this computer needs it.
    public let plainHTTP: Bool
    public let scheme: Scheme
    /// C28A: local key names → credential names (v1: `main`).
    public let keys: [String: String]
    /// C28A: what the broker adds to every request, in order.
    public let additions: [Addition]
    /// C28A: limits above v1's ranges (v2 only), shown, not refused.
    public let warnings: [String]
    /// C28B: token minters by name (v1 `github-app`: `main`).
    public let mints: [String: Minter]
    /// C28B: every minter's reserved path prefixes and token path, lowercased, as segments.
    public var reservedPaths: [[String]] {
        mints.keys.sorted().flatMap { mints[$0]!.reserved + [mints[$0]!.path] }
            .map { $0.lowercased().split(separator: "/").map(String.init) }
    }
    /// The credential, when the policy uses exactly one.
    public var credentialName: String? { credentialNames.count == 1 ? credentialNames[0] : nil }
    /// Every credential the policy uses, sorted.
    public var credentialNames: [String] { Array(Set(keys.values)).sorted() }
    public let rules: [Rule]
    public let requestHeaders: Set<String>
    public let responseHeaders: Set<String>
    public let maxBodyBytes: Int
    public let contentTypes: Set<String>
    public let fieldAllow: [String: Set<String>]
    public let perVM: Limits
    public let guestEnvironment: [String: String]
    /// B01B1: the template a policy was made from. Enforcement ignores it.
    public let template: TemplateRef?

    public struct TemplateRef: Equatable, Sendable {
        public let name: String
        public let version: Int
        public let groups: [String]
    }
}

public struct PolicyError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

func jsonInteger(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, !isBooleanNumber(number),
          !isFloatNumber(number) else { return nil }
    return number.intValue
}

func exactKeys(_ object: [String: Any], required: Set<String>, optional: Set<String> = [], _ what: String) throws {
    if let unknown = Set(object.keys).subtracting(required).subtracting(optional).sorted().first {
        throw PolicyError("\(what): unknown field \(unknown)")
    }
    if let missing = required.subtracting(object.keys).sorted().first {
        throw PolicyError("\(what): missing field \(missing)")
    }
}

/// Names: policies, credentials, grants and template parameters.
public func validName(_ text: String, max: Int = 64) -> Bool {
    (1...max).contains(text.utf8.count) && text.utf8.first.map(isAlnum) == true
        && text.utf8.allSatisfy { isAlnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f }
}

func isAlnum(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
}

private func validHeaderName(_ text: String) -> Bool {
    (1...64).contains(text.utf8.count) && text.utf8.allSatisfy {
        (0x30...0x39).contains($0) || (0x61...0x7a).contains($0) || $0 == 0x2d
    }
}

/// Headers the guest may never set and the broker never forwards.
public let forbiddenRequestHeaders: Set<String> = [
    "authorization", "cookie", "host", "forwarded", "connection", "transfer-encoding", "upgrade", "te",
    "content-length", "expect", "keep-alive", "trailer", "proxy-authorization", "proxy-connection",
]

/// L10G: headers never forwarded, though a policy may list them (they were
/// allowed before): the response must be one whole, unencoded body, which the
/// echo guard can scan, so no compression is asked for and no range.
public let strippedRequestHeaders: Set<String> = ["accept-encoding", "range", "if-range"]
public let forbiddenResponseHeaders: Set<String> = [
    "set-cookie", "www-authenticate", "proxy-authenticate", "connection", "transfer-encoding",
    "content-length", "content-encoding", "keep-alive", "trailer", "upgrade", "location",
]

/// C28A: HTTP's framing, which the broker writes itself: never forwarded,
/// never added, in any version.
public let framingRequestHeaders: Set<String> = [
    "host", "content-length", "transfer-encoding", "connection", "te", "trailer", "keep-alive", "expect", "upgrade",
    "proxy-connection",
]
public let framingResponseHeaders: Set<String> = [
    "connection", "transfer-encoding", "content-length", "content-encoding", "keep-alive", "trailer", "upgrade",
]
/// C28A: v2's default deny lists (v1's lists less the framing); a policy's own `deny` replaces them.
public let defaultDeniedRequestHeaders = ["authorization", "cookie", "forwarded", "proxy-*", "x-forwarded-*"]
public let defaultDeniedResponseHeaders = ["set-cookie", "www-authenticate", "proxy-authenticate", "location"]

/// `pattern` is a name, or `PREFIX-*`.
func headerMatches(_ name: String, _ pattern: String) -> Bool {
    pattern.hasSuffix("*") ? name.hasPrefix(String(pattern.dropLast())) : name == pattern
}

extension BrokerPolicy.Addition {
    var placeDescription: String {
        switch place {
        case .header(let name): "header \(name)"
        case .query(let name): "query parameter \(name)"
        }
    }
}

func requestHeaderForbidden(_ name: String) -> Bool {
    forbiddenRequestHeaders.contains(name) || name.hasPrefix("proxy-") || name.hasPrefix("x-forwarded-")
}

extension BrokerPolicy {
    /// Loads `directory/NAME.json`: a regular file owned by this user, mode 0600.
    public static func load(directory: String, name: String) throws -> BrokerPolicy {
        guard validName(name) else { throw PolicyError("policy name: 1-64 of A-Z a-z 0-9 . _ -") }
        let path = directory + "/" + name + ".json"
        var info = stat()
        guard lstat(path, &info) == 0 else { throw PolicyError("not found") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw PolicyError("not a regular file") }
        guard info.st_uid == getuid() else { throw PolicyError("not owned by this user") }
        guard info.st_mode & 0o077 == 0 else { throw PolicyError("mode must be 0600") }
        guard info.st_size <= 64 * 1024, let data = FileManager.default.contents(atPath: path) else {
            throw PolicyError("larger than 64 KiB")
        }
        let policy = try parse(data)
        guard policy.name == name else { throw PolicyError("name does not match the file name") }
        return policy
    }

    public static func parse(_ data: Data) throws -> BrokerPolicy {
        guard let root = try? BrokerJSON.object(data) as? [String: Any] else {
            throw PolicyError("policy: not a JSON object")
        }
        switch jsonInteger(root["version"]) {
        case 1: return try parseV1(root)
        case 2: return try parseV2(root)
        default: throw PolicyError("version: 1 or 2")
        }
    }

    static func parseV1(_ root: [String: Any]) throws -> BrokerPolicy {
        try exactKeys(root, required: ["version", "name", "upstream", "auth", "rules", "requestHeaders",
                                       "responseHeaders", "body", "perVM"], optional: ["guestEnvironment", "template"], "policy")
        guard let name = root["name"] as? String, validName(name) else { throw PolicyError("name: 1-64 of A-Z a-z 0-9 . _ -") }

        guard let upstream = root["upstream"] as? [String: Any] else { throw PolicyError("upstream: an object") }
        try exactKeys(upstream, required: ["origin"], optional: ["tlsPinSHA256"], "upstream")
        let origin = try parseOrigin(upstream["origin"])
        var pin: [UInt8]?
        if let raw = upstream["tlsPinSHA256"], !(raw is NSNull) {
            guard let text = raw as? String, text.count == 64, let bytes = hexBytes(text) else {
                throw PolicyError("upstream.tlsPinSHA256: 64 lowercase hex characters")
            }
            guard origin.scheme == "https" else { throw PolicyError("upstream.tlsPinSHA256: only for https") }
            pin = bytes
        }

        guard let auth = root["auth"] as? [String: Any], let schemeName = auth["scheme"] as? String else {
            throw PolicyError("auth: an object with a scheme")
        }
        let scheme: Scheme
        switch schemeName {
        case "none":
            try exactKeys(auth, required: ["scheme"], "auth"); scheme = .none
        case "bearer":
            try exactKeys(auth, required: ["scheme", "credential"], "auth"); scheme = .bearer
        case "basic":
            try exactKeys(auth, required: ["scheme", "credential"], "auth"); scheme = .basic
        case "header":
            try exactKeys(auth, required: ["scheme", "credential", "header"], "auth")
            guard let header = auth["header"] as? String, validHeaderName(header), !requestHeaderForbidden(header) else {
                throw PolicyError("auth.header: a lowercase header name that is not reserved")
            }
            scheme = .header(header)
        case "query":
            try exactKeys(auth, required: ["scheme", "credential", "query"], "auth")
            guard let query = auth["query"] as? String, validName(query) else { throw PolicyError("auth.query: a parameter name") }
            scheme = .query(query)
        case "path":
            try exactKeys(auth, required: ["scheme", "credential"], "auth"); scheme = .path
        case "authorization":
            try exactKeys(auth, required: ["scheme", "credential", "type"], "auth")
            guard let type = auth["type"] as? String, (1...32).contains(type.utf8.count),
                  type.utf8.first.map({ (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) }) == true,
                  type.utf8.allSatisfy({ isAlnum($0) || $0 == 0x2d })
            else { throw PolicyError("auth.type: 1-32 of A-Z a-z 0-9 -, starting with a letter") }
            guard !["bearer", "basic"].contains(type.lowercased()) else {
                throw PolicyError("auth.type: use the \(type.lowercased()) scheme for \(type)")
            }
            scheme = .authorization(type)
        case "github-app":
            try exactKeys(auth, required: ["scheme", "credential", "appId", "installationId"],
                          optional: ["repositories", "permissions"], "auth")
            scheme = .githubApp(try parseGitHubApp(auth))
        default:
            throw PolicyError("auth.scheme: none, bearer, header, basic, query, path, authorization or github-app")
        }
        var credential: String?
        if scheme != .none {
            guard let value = auth["credential"] as? String, validName(value, max: 128) else {
                throw PolicyError("auth.credential: a credential name")
            }
            credential = value
            if origin.scheme == "http" { throw PolicyError("auth: credentials require an https origin") }
        }

        guard let ruleList = root["rules"] as? [[String: Any]], (1...128).contains(ruleList.count) else {
            throw PolicyError("rules: 1-128 objects")
        }
        var rules: [Rule] = []
        for item in ruleList {
            let rule = try parseRule(item)
            if case .query(let parameter) = scheme, rule.query.contains(parameter) {
                throw PolicyError("rules: the auth query parameter cannot be a guest query parameter")
            }
            let slots = rule.segments.filter { if case .credential = $0 { true } else { false } }.count
            if scheme == .path, slots != 1 {
                throw PolicyError("rules: \(rule.method) \(rule.path) needs one {credential} segment (the path scheme)")
            }
            if scheme != .path, slots != 0 {
                throw PolicyError("rules: \(credentialSlot) in \(rule.path) needs the path auth scheme")
            }
            if let problem = minterConflict(rule, v1Mints(scheme)) { throw PolicyError("rules: " + problem) }
            guard !rules.contains(where: { $0.method == rule.method && $0.path == rule.path }) else {
                throw PolicyError("rules: duplicate \(rule.method) \(rule.path)")
            }
            rules.append(rule)
        }

        let requestHeaders = try headerList(root["requestHeaders"], "requestHeaders") { requestHeaderForbidden($0) }
        if case .header(let header) = scheme, requestHeaders.contains(header) {
            throw PolicyError("requestHeaders: cannot include the auth header")
        }
        let responseHeaders = try headerList(root["responseHeaders"], "responseHeaders") {
            forbiddenResponseHeaders.contains($0)
        }

        let (maxKiB, types, fieldAllow) = try parseBody(root["body"])
        var unused: [String] = []
        let perVM = try parseLimits(root["perVM"], bounds: Limits.ranges, warnings: &unused)
        return BrokerPolicy(
            version: 1, name: name, origin: origin, pinSHA256: pin, plainHTTP: false, scheme: scheme,
            keys: credential.map { ["main": $0] } ?? [:], additions: v1Additions(scheme), warnings: [],
            mints: v1Mints(scheme), rules: rules, requestHeaders: requestHeaders, responseHeaders: responseHeaders, maxBodyBytes: maxKiB * 1024,
            contentTypes: Set(types), fieldAllow: fieldAllow, perVM: perVM,
            guestEnvironment: try parseEnvironment(root["guestEnvironment"]), template: try parseTemplateRef(root["template"]))
    }

    /// C28A: v1's ranges become warnings; these bounds only keep values sane.
    static let v2Bounds: [String: ClosedRange<Int>] = [
        "requestsPerMinute": 1...1_000_000, "concurrency": 1...4096, "responseMiB": 1...65536,
        "timeoutSeconds": 1...604_800, "idleSeconds": 1...604_800,
    ]

    /// C28A: a version 2 policy. What is allowed is the file's: its keys and
    /// where they go (`add`), the headers (allow and deny), plain http by flag.
    /// The code keeps three rules: a key only where `add` or a rule segment
    /// puts it, never one the VM can set; a key over http only to this
    /// computer; HTTP's framing headers are the broker's.
    static func parseV2(_ root: [String: Any]) throws -> BrokerPolicy {
        try exactKeys(root, required: ["version", "name", "upstream", "rules", "requestHeaders", "responseHeaders",
                                       "body", "perVM"],
                      optional: ["keys", "add", "mint", "guestEnvironment", "template"], "policy")
        guard let name = root["name"] as? String, validName(name) else { throw PolicyError("name: 1-64 of A-Z a-z 0-9 . _ -") }

        guard let upstream = root["upstream"] as? [String: Any] else { throw PolicyError("upstream: an object") }
        try exactKeys(upstream, required: ["origin"], optional: ["tlsPinSHA256", "plainHTTP"], "upstream")
        var plainHTTP = false
        if let raw = upstream["plainHTTP"] {
            guard let number = raw as? NSNumber, isBooleanNumber(number) else {
                throw PolicyError("upstream.plainHTTP: true or false")
            }
            plainHTTP = number.boolValue
        }
        let origin = try parseOrigin(upstream["origin"], plainHTTP: plainHTTP)
        if plainHTTP, origin.scheme != "http" { throw PolicyError("upstream.plainHTTP: only for an http:// origin") }
        var pin: [UInt8]?
        if let raw = upstream["tlsPinSHA256"], !(raw is NSNull) {
            guard let text = raw as? String, text.count == 64, let bytes = hexBytes(text) else {
                throw PolicyError("upstream.tlsPinSHA256: 64 lowercase hex characters")
            }
            guard origin.scheme == "https" else { throw PolicyError("upstream.tlsPinSHA256: only for https") }
            pin = bytes
        }

        var keys: [String: String] = [:]
        if let raw = root["keys"] {
            guard let fields = raw as? [String: Any], fields.count <= 8 else { throw PolicyError("keys: up to 8, name: credential") }
            for (local, value) in fields.sorted(by: { $0.key < $1.key }) {
                guard validName(local), let credential = value as? String, validName(credential, max: 128) else {
                    throw PolicyError("keys.\(local): a key name and a credential name")
                }
                keys[local] = credential
            }
        }
        // Rule 2: a key never goes over a network in cleartext.
        if !keys.isEmpty, origin.scheme == "http", !origin.isLoopback {
            throw PolicyError("keys: a key is never sent over plain http to \(origin.host); use https, or no keys")
        }

        var mints: [String: Minter] = [:]
        if let raw = root["mint"] {
            guard let fields = raw as? [String: Any], (1...4).contains(fields.count) else {
                throw PolicyError("mint: 1-4 minters, name: minter")
            }
            for (local, value) in fields.sorted(by: { $0.key < $1.key }) {
                guard validName(local), let item = value as? [String: Any] else { throw PolicyError("mint.\(local): an object") }
                let minter = try parseMinter(item, "mint.\(local)")
                guard keys[minter.key] != nil else { throw PolicyError("mint.\(local).key: \(minter.key) is not in keys") }
                mints[local] = minter
            }
            // Minting signs with a key: only over TLS.
            guard origin.scheme == "https" else { throw PolicyError("mint: needs an https origin") }
        }
        let mintKeys = Set(mints.values.map(\.key))

        var additions: [Addition] = []
        if let raw = root["add"] {
            guard let list = raw as? [[String: Any]], list.count <= 16 else { throw PolicyError("add: up to 16 objects") }
            for (index, item) in list.enumerated() {
                let addition = try parseAddition(item, index)
                for key in addition.keyNames where keys[key] == nil {
                    throw PolicyError("add[\(index)]: {key:\(key)} is not in keys")
                }
                // Rule 1: a minter's key is never sent.
                if let key = addition.keyNames.first(where: mintKeys.contains) {
                    throw PolicyError("add[\(index)]: {key:\(key)} signs a minter's requests and is never sent; use {mint:NAME}")
                }
                for minter in addition.mintNames where mints[minter] == nil {
                    throw PolicyError("add[\(index)]: {mint:\(minter)} is not in mint")
                }
                guard !additions.contains(where: { $0.place == addition.place }) else {
                    throw PolicyError("add[\(index)]: adds the same \(addition.placeDescription) twice")
                }
                additions.append(addition)
            }
        }
        let addedHeaders = Set(additions.compactMap { if case .header(let name) = $0.place { name } else { nil } })
        let addedQuery = Set(additions.compactMap { if case .query(let name) = $0.place { name } else { nil } })

        guard let ruleList = root["rules"] as? [[String: Any]], (1...128).contains(ruleList.count) else {
            throw PolicyError("rules: 1-128 objects")
        }
        var rules: [Rule] = []
        var pathKeys = Set<String>()
        for item in ruleList {
            let rule = try parseRule(item, version: 2)
            for case .credential(_, let key) in rule.segments {
                guard keys[key] != nil else { throw PolicyError("rules: {key:\(key)} in \(rule.path) is not in keys") }
                guard !mintKeys.contains(key) else {
                    throw PolicyError("rules: {key:\(key)} in \(rule.path) signs a minter's requests and is never sent")
                }
                pathKeys.insert(key)
            }
            if let problem = minterConflict(rule, mints) { throw PolicyError("rules: " + problem) }
            // Rule 1: the VM can't set a query parameter the broker adds.
            if let name = rule.query.intersection(addedQuery).sorted().first {
                throw PolicyError("rules: \(rule.method) \(rule.path) lets the VM set \(name), which add sets")
            }
            guard !rules.contains(where: { $0.method == rule.method && $0.path == rule.path }) else {
                throw PolicyError("rules: duplicate \(rule.method) \(rule.path)")
            }
            rules.append(rule)
        }
        let used = Set(additions.flatMap(\.keyNames)).union(pathKeys).union(mintKeys)
        if let unused = Set(keys.keys).subtracting(used).sorted().first {
            throw PolicyError("keys.\(unused): not used by add, a rule or a minter")
        }
        if let unused = Set(mints.keys).subtracting(additions.flatMap(\.mintNames)).sorted().first {
            throw PolicyError("mint.\(unused): not used by add")
        }

        let requestHeaders = try v2HeaderList(root["requestHeaders"], "requestHeaders", framing: framingRequestHeaders,
                                              defaultDeny: defaultDeniedRequestHeaders, added: addedHeaders)
        let responseHeaders = try v2HeaderList(root["responseHeaders"], "responseHeaders", framing: framingResponseHeaders,
                                               defaultDeny: defaultDeniedResponseHeaders, added: [])

        let (maxKiB, types, fieldAllow) = try parseBody(root["body"])
        var warnings: [String] = []
        let perVM = try parseLimits(root["perVM"], bounds: v2Bounds, warnings: &warnings)
        return BrokerPolicy(
            version: 2, name: name, origin: origin, pinSHA256: pin, plainHTTP: plainHTTP,
            scheme: keys.isEmpty ? .none : .configured, keys: keys, additions: additions, warnings: warnings,
            mints: mints, rules: rules, requestHeaders: requestHeaders, responseHeaders: responseHeaders, maxBodyBytes: maxKiB * 1024,
            contentTypes: Set(types), fieldAllow: fieldAllow, perVM: perVM,
            guestEnvironment: try parseEnvironment(root["guestEnvironment"]), template: try parseTemplateRef(root["template"]))
    }

    /// C28B: one minter. `kind` picks the code that signs; the rest is the
    /// policy's: the request, the answer's fields and the reserved paths.
    static func parseMinter(_ item: [String: Any], _ what: String) throws -> Minter {
        guard let kind = item["kind"] as? String else { throw PolicyError("\(what).kind: github-app") }
        guard kind == "github-app" else { throw PolicyError("\(what).kind: \(kind) is not a kind this koala has (github-app)") }
        try exactKeys(item, required: ["kind", "key", "appId", "installationId", "request", "answer"],
                      optional: ["repositories", "permissions", "reserved"], what)
        guard let key = item["key"] as? String, validName(key) else { throw PolicyError("\(what).key: a name in keys") }
        let app: GitHubApp
        do { app = try parseGitHubApp(item) } catch let error as PolicyError {
            throw PolicyError(error.description.replacingOccurrences(of: "auth.", with: what + "."))
        }

        guard let request = item["request"] as? [String: Any] else { throw PolicyError("\(what).request: an object") }
        try exactKeys(request, required: ["method", "path"], optional: ["headers"], what + ".request")
        guard let method = request["method"] as? String, ["GET", "POST", "PUT", "PATCH"].contains(method) else {
            throw PolicyError("\(what).request.method: GET, POST, PUT or PATCH")
        }
        guard let template = request["path"] as? String, template.hasPrefix("/"), (2...256).contains(template.utf8.count)
        else { throw PolicyError("\(what).request.path: an absolute path") }
        let path = template.replacingOccurrences(of: "{installationId}", with: String(app.installationId))
            .replacingOccurrences(of: "{appId}", with: app.appId)
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy(pathByteAllowed) }) else {
            throw PolicyError("\(what).request.path: segments of A-Z a-z 0-9 - . _ ~; only {installationId} and {appId}")
        }
        var headers: [String: String] = [:]
        if let raw = request["headers"] {
            guard let fields = raw as? [String: Any], fields.count <= 16 else {
                throw PolicyError("\(what).request.headers: up to 16, name: value")
            }
            for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
                guard validHeaderName(name), !framingRequestHeaders.contains(name),
                      !["authorization", "user-agent", "content-type", "cookie"].contains(name)
                else { throw PolicyError("\(what).request.headers.\(name): a lowercase name the minter doesn't set itself") }
                guard let text = value as? String, (1...512).contains(text.utf8.count),
                      text.utf8.allSatisfy({ (0x20...0x7e).contains($0) })
                else { throw PolicyError("\(what).request.headers.\(name): 1-512 printable ASCII characters") }
                headers[name] = text
            }
        }

        guard let answer = item["answer"] as? [String: Any] else { throw PolicyError("\(what).answer: an object") }
        try exactKeys(answer, required: ["status", "token", "expiresAt"], what + ".answer")
        guard let status = jsonInteger(answer["status"]), (200...299).contains(status) else {
            throw PolicyError("\(what).answer.status: 200-299")
        }
        guard let token = answer["token"] as? String, validName(token), let expires = answer["expiresAt"] as? String,
              validName(expires) else { throw PolicyError("\(what).answer: token and expiresAt, field names") }

        var reserved: [String] = []
        if let raw = item["reserved"] {
            guard let list = raw as? [String], list.count <= 16, list.allSatisfy({ prefix in
                prefix.hasPrefix("/") && prefix.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(pathByteAllowed) }
            }) else { throw PolicyError("\(what).reserved: up to 16 path prefixes (/app)") }
            reserved = list
        }
        return Minter(kind: .githubApp(app), key: key, method: method, path: path, headers: headers, status: status,
                      tokenField: token, expiresField: expires, reserved: reserved)
    }

    /// `{"header": NAME, "value": TEMPLATE}` or `{"query": NAME, "value": TEMPLATE}`.
    static func parseAddition(_ item: [String: Any], _ index: Int) throws -> Addition {
        let what = "add[\(index)]"
        let place: Addition.Place
        if item["header"] != nil {
            try exactKeys(item, required: ["header", "value"], what)
            guard let header = item["header"] as? String, validHeaderName(header),
                  !framingRequestHeaders.contains(header), !strippedRequestHeaders.contains(header)
            else { throw PolicyError("\(what).header: a lowercase header name that isn't HTTP's framing") }
            place = .header(header)
        } else if item["query"] != nil {
            try exactKeys(item, required: ["query", "value"], what)
            guard let query = item["query"] as? String, validName(query) else { throw PolicyError("\(what).query: a parameter name") }
            place = .query(query)
        } else {
            throw PolicyError("\(what): a header or a query parameter, with a value")
        }
        guard let text = item["value"] as? String, (1...512).contains(text.utf8.count),
              text.utf8.allSatisfy({ (0x20...0x7e).contains($0) })
        else { throw PolicyError("\(what).value: 1-512 printable ASCII characters") }
        return Addition(place: place, value: try parseValue(text, what + ".value"))
    }

    /// Text with `{key:NAME}` and `{key:NAME|base64}`; any other `{` or `}` is refused.
    static func parseValue(_ text: String, _ what: String) throws -> [ValuePart] {
        var parts: [ValuePart] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            guard let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) else {
                parts.append(.literal(String(rest))); break
            }
            if open > rest.startIndex { parts.append(.literal(String(rest[..<open]))) }
            guard rest[open] == "{", let close = rest[open...].firstIndex(of: "}") else {
                throw PolicyError("\(what): a stray brace; only {key:NAME}, {key:NAME|base64} and {mint:NAME}")
            }
            let inner = rest[rest.index(after: open)..<close]
            if inner.hasPrefix("mint:") {
                let name = String(inner.dropFirst(5))
                guard validName(name) else { throw PolicyError("\(what): {mint:\(name)} is not a minter name") }
                parts.append(.mint(name))
                rest = rest[rest.index(after: close)...]
                continue
            }
            guard inner.hasPrefix("key:") else {
                throw PolicyError("\(what): unknown {\(inner)}; only {key:NAME} and {mint:NAME}")
            }
            var name = String(inner.dropFirst(4))
            var base64 = false
            if name.hasSuffix("|base64") { name.removeLast(7); base64 = true }
            guard validName(name) else { throw PolicyError("\(what): {key:\(name)} is not a key name") }
            parts.append(base64 ? .keyBase64(name) : .key(name))
            rest = rest[rest.index(after: close)...]
        }
        return parts
    }

    /// A list (allowed; the default deny) or `{"allow": [...], "deny": [...]}`.
    /// What is forwarded: allow, which may hold neither a denied nor a framing
    /// header, nor (rule 1) one the broker adds.
    static func v2HeaderList(_ value: Any?, _ what: String, framing: Set<String>, defaultDeny: [String],
                             added: Set<String>) throws -> Set<String> {
        var allowValue: Any? = value
        var deny = defaultDeny
        if let fields = value as? [String: Any] {
            try exactKeys(fields, required: ["allow"], optional: ["deny"], what)
            allowValue = fields["allow"]
            if let raw = fields["deny"] {
                // A name, or PREFIX-* for every name that starts with PREFIX-.
                guard let list = raw as? [String], list.count <= 32,
                      list.allSatisfy({ validHeaderName($0.hasSuffix("-*") ? String($0.dropLast(2)) : $0) })
                else { throw PolicyError("\(what).deny: up to 32 lowercase header names (or PREFIX-*)") }
                deny = list
            }
        }
        let allow = try headerList(allowValue, what + (value is [String: Any] ? ".allow" : "")) { framing.contains($0) }
        for name in allow.sorted() {
            if let pattern = deny.first(where: { headerMatches(name, $0) }) {
                throw PolicyError("\(what): \(name) is denied (\(pattern)); remove it from deny to allow it")
            }
            if added.contains(name) { throw PolicyError("\(what): \(name) is set by add, so the VM can't send it") }
        }
        return allow
    }
    static func v1Additions(_ scheme: Scheme) -> [Addition] {
        // `Authorization` as v1 has always sent it: the requests stay byte-identical.
        let authorization = Addition.Place.header("Authorization")
        switch scheme {
        case .bearer: return [Addition(place: authorization, value: [.literal("Bearer "), .key("main")])]
        case .githubApp: return [Addition(place: authorization, value: [.literal("Bearer "), .mint("main")])]
        case .header(let name): return [Addition(place: .header(name), value: [.key("main")])]
        case .basic: return [Addition(place: authorization, value: [.literal("Basic "), .keyBase64("main")])]
        case .query(let name): return [Addition(place: .query(name), value: [.key("main")])]
        case .authorization(let type): return [Addition(place: authorization, value: [.literal(type + " "), .key("main")])]
        case .none, .path, .configured: return []
        }
    }

    /// C28B: what a v1 `github-app` policy means: GitHub's token request, as
    /// B01C1 always sent it, signed with `main`.
    static func v1Mints(_ scheme: Scheme) -> [String: Minter] {
        guard case .githubApp(let app) = scheme else { return [:] }
        return ["main": Minter(kind: .githubApp(app), key: "main", method: "POST",
                               path: "/app/installations/\(app.installationId)/access_tokens",
                               headers: ["accept": "application/vnd.github+json", "x-github-api-version": "2022-11-28"],
                               status: 201, tokenField: "token", expiresField: "expires_at",
                               reserved: ["/app", "/installation"])]
    }

    static func parseBody(_ value: Any?) throws -> (Int, [String], [String: Set<String>]) {
        guard let body = value as? [String: Any] else { throw PolicyError("body: an object") }
        try exactKeys(body, required: ["maxKiB", "contentTypes"], optional: ["fieldAllow"], "body")
        guard let maxKiB = jsonInteger(body["maxKiB"]), (1...16384).contains(maxKiB) else {
            throw PolicyError("body.maxKiB: 1-16384")
        }
        guard let types = body["contentTypes"] as? [String], types.count <= 8,
              types.allSatisfy({ (1...128).contains($0.count) && $0 == $0.lowercased() && !$0.contains(";") })
        else { throw PolicyError("body.contentTypes: up to 8 lowercase media types") }
        var fieldAllow: [String: Set<String>] = [:]
        if let raw = body["fieldAllow"] {
            guard let fields = raw as? [String: Any], fields.count <= 8 else { throw PolicyError("body.fieldAllow: an object") }
            for (field, values) in fields.sorted(by: { $0.key < $1.key }) {
                guard validName(field), let list = values as? [String], (1...64).contains(list.count),
                      list.allSatisfy({ (1...256).contains($0.utf8.count) })
                else { throw PolicyError("body.fieldAllow.\(field): 1-64 strings") }
                fieldAllow[field] = Set(list)
            }
        }
        return (maxKiB, types, fieldAllow)
    }

    /// `bounds` refuse; values above v1's ranges (when `bounds` are wider) are warnings.
    static func parseLimits(_ value: Any?, bounds: [String: ClosedRange<Int>], warnings: inout [String]) throws -> Limits {
        guard let perVMObject = value as? [String: Any] else { throw PolicyError("perVM: an object") }
        try exactKeys(perVMObject, required: Limits.keys, "perVM")
        var perVM = Limits(requestsPerMinute: 0, concurrency: 0, responseMiB: 0, timeoutSeconds: 0, idleSeconds: 0)
        for key in Limits.keys.sorted() {
            guard let number = jsonInteger(perVMObject[key]), bounds[key]!.contains(number) else {
                throw PolicyError("perVM.\(key): out of range (\(bounds[key]!.lowerBound)-\(bounds[key]!.upperBound))")
            }
            if number > Limits.ranges[key]!.upperBound {
                warnings.append("perVM.\(key) \(number) is above the usual \(Limits.ranges[key]!.upperBound)")
            }
            perVM.set(key, number)
        }
        return perVM
    }

    static func parseEnvironment(_ value: Any?) throws -> [String: String] {
        var environment: [String: String] = [:]
        guard let raw = value else { return environment }
        guard let fields = raw as? [String: Any], fields.count <= 16 else { throw PolicyError("guestEnvironment: an object") }
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            guard (1...64).contains(key.utf8.count), key.utf8.allSatisfy({ isAlnum($0) || $0 == 0x5f }),
                  key.utf8.first.map({ !(0x30...0x39).contains($0) }) == true,
                  let text = value as? String, text.utf8.count <= 512, !text.contains("\0")
            else { throw PolicyError("guestEnvironment.\(key): a variable name and a string") }
            environment[key] = text
        }
        return environment
    }

    static func parseTemplateRef(_ value: Any?) throws -> TemplateRef? {
        guard let raw = value else { return nil }
        guard let fields = raw as? [String: Any] else { throw PolicyError("template: an object") }
        try exactKeys(fields, required: ["name", "version", "groups"], "template")
        guard let templateName = fields["name"] as? String, validName(templateName) else {
            throw PolicyError("template.name: a template name")
        }
        guard let version = jsonInteger(fields["version"]), (1...10000).contains(version) else {
            throw PolicyError("template.version: 1-10000")
        }
        guard let groups = fields["groups"] as? [String], (1...16).contains(groups.count),
              groups.allSatisfy({ validName($0) }), Set(groups).count == groups.count
        else { throw PolicyError("template.groups: 1-16 distinct group names") }
        return TemplateRef(name: templateName, version: version, groups: groups)
    }

    /// `plainHTTP` (C28A, v2's flag): http:// to a host that isn't this computer.
    static func parseOrigin(_ value: Any?, plainHTTP: Bool = false) throws -> Origin {
        guard let text = value as? String, text.count <= 256, let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), var host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
        else { throw PolicyError("upstream.origin: scheme://host[:port], with an optional path such as /api, and no query or user") }
        // C27: Linux's Foundation keeps an IPv6 host's brackets ("[::1]"); `text` adds them back.
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { throw PolicyError("upstream.origin: invalid host") }
        let path = try parseOriginPath(components.percentEncodedPath)
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && (loopback || plainHTTP)) else {
            throw PolicyError(scheme == "http"
                ? "upstream.origin: http to \(host), which isn't this computer, needs \"plainHTTP\": true (a version 2 policy)"
                : "upstream.origin: https, or http for a loopback host")
        }
        guard host.utf8.allSatisfy({ isAlnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x3a }) else {
            throw PolicyError("upstream.origin: invalid host")
        }
        if let port = components.port, !(1...65535).contains(port) { throw PolicyError("upstream.origin: invalid port") }
        return Origin(scheme: scheme, host: host, port: components.port, path: path)
    }

    /// C27: an origin's path prefix: "" or "/seg[/seg…]" of A-Z a-z 0-9 . _ ~ -,
    /// no "." or ".." segment, at most 8 segments and 128 characters; one
    /// trailing "/" is dropped.
    static func parseOriginPath(_ raw: String) throws -> String {
        var path = raw
        if path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { return "" }
        let refused = PolicyError("upstream.origin: its path must be like /api: segments of A-Z a-z 0-9 . _ ~ -, at most 8")
        guard path.hasPrefix("/"), path.utf8.count <= 128 else { throw refused }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count <= 8 else { throw refused }
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                  segment.utf8.allSatisfy({ isAlnum($0) || $0 == 0x2e || $0 == 0x5f || $0 == 0x7e || $0 == 0x2d })
            else { throw refused }
        }
        return path
    }

    /// C28A: `PREFIX{key:NAME}`, a v2 rule's key segment: (PREFIX, NAME).
    static func keySlot(_ text: String) -> (String, String)? {
        guard text.hasSuffix("}"), let open = text.range(of: "{key:", options: .backwards) else { return nil }
        let name = String(text[open.upperBound..<text.index(before: text.endIndex)])
        return validName(name) ? (String(text[..<open.lowerBound]), name) : nil
    }

    static func parseRule(_ item: [String: Any], version: Int = 1) throws -> Rule {
        try exactKeys(item, required: ["method", "path"], optional: ["params", "query"], "rule")
        guard let method = item["method"] as? String, ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else {
            throw PolicyError("rule.method: GET, POST, PUT, PATCH or DELETE")
        }
        guard let path = item["path"] as? String, path.hasPrefix("/"), path.utf8.count <= 512 else {
            throw PolicyError("rule.path: an absolute path")
        }
        var segments: [Segment] = []
        var names = Set<String>()
        for part in path.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let text = String(part)
            if case .tail = segments.last { throw PolicyError("rule.path: {name*} must be the last segment") }
            if text.hasPrefix("{") && text.hasSuffix("*}") {
                // B01C1: the rest of the path, one or more segments.
                let name = String(text.dropFirst().dropLast(2))
                guard validName(name), name != "credential", names.insert(name).inserted else {
                    throw PolicyError("rule.path: bad parameter {\(name)*}")
                }
                segments.append(.tail(name))
            } else if text.hasSuffix(credentialSlot) || (version == 2 && keySlot(text) != nil) {
                // B01B2: where a path policy puts the key; one per rule. v1's
                // `{credential}` is the key `main`; v2 names it (C28A).
                guard version == 1 || !text.hasSuffix(credentialSlot) else {
                    throw PolicyError("rule.path: \(text): a version 2 policy names its key, PREFIX{key:NAME}")
                }
                let (prefix, key) = version == 1 ? (String(text.dropLast(credentialSlot.count)), "main") : keySlot(text)!
                let slot = version == 1 ? "PREFIX{credential}" : "PREFIX{key:NAME}"
                guard prefix.utf8.count <= 64, prefix.utf8.allSatisfy({ isAlnum($0) || [0x2d, 0x2e, 0x5f, 0x7e].contains($0) }),
                      !segments.contains(where: { if case .credential = $0 { true } else { false } })
                else { throw PolicyError("rule.path: one \(slot) segment, with PREFIX of A-Z a-z 0-9 - . _ ~") }
                segments.append(.credential(prefix: prefix, key: key))
            } else if text.hasPrefix("{") && text.hasSuffix("}") {
                let name = String(text.dropFirst().dropLast())
                guard validName(name), names.insert(name).inserted else { throw PolicyError("rule.path: bad parameter {\(name)}") }
                segments.append(.parameter(name))
            } else {
                guard validLiteral(text) else { throw PolicyError("rule.path: invalid segment \"\(text)\"") }
                segments.append(.literal(text))
            }
        }
        var params: [String: Set<String>] = [:]
        if let raw = item["params"] {
            guard let fields = raw as? [String: Any] else { throw PolicyError("rule.params: an object") }
            for (name, values) in fields {
                guard name != "credential" else { throw PolicyError("rule.params: {credential} is the key's place, not a parameter") }
                guard names.contains(name) else { throw PolicyError("rule.params: \(name) is not in the path") }
                guard !segments.contains(.tail(name)) else { throw PolicyError("rule.params: {\(name)*} can't be limited") }
                guard let list = values as? [String], (1...256).contains(list.count), list.allSatisfy(validSegment) else {
                    throw PolicyError("rule.params.\(name): 1-256 segment values")
                }
                params[name] = Set(list)
            }
        }
        var query = Set<String>()
        if let raw = item["query"] {
            guard let list = raw as? [String], list.count <= 32, list.allSatisfy({ validName($0) }) else {
                throw PolicyError("rule.query: up to 32 parameter names")
            }
            query = Set(list)
        }
        return Rule(method: method, path: path, segments: segments, params: params, query: query)
    }

    static func headerList(_ value: Any?, _ what: String, forbidden: (String) -> Bool) throws -> Set<String> {
        guard let list = value as? [String], list.count <= 32 else { throw PolicyError("\(what): up to 32 header names") }
        for name in list {
            guard validHeaderName(name) else { throw PolicyError("\(what): \(name) is not a lowercase header name") }
            guard !forbidden(name) else { throw PolicyError("\(what): \(name) can never be listed") }
        }
        return Set(list)
    }
}

/// One path segment: unreserved characters only, never "." or "..".
func validSegment(_ text: String) -> Bool {
    (1...128).contains(text.utf8.count) && text != "." && text != ".."
        && text.utf8.allSatisfy { isAlnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f || $0 == 0x7e }
}

/// A rule's literal segment: as `validSegment`, and `@` (B01B2: Discord's `/users/@me`).
func validLiteral(_ text: String) -> Bool {
    (1...128).contains(text.utf8.count) && text != "." && text != ".."
        && text.utf8.allSatisfy { isAlnum($0) || [0x2d, 0x2e, 0x5f, 0x7e, 0x40].contains($0) }
}

/// B01B2: the rule segment suffix that marks the key's place in a path policy.
let credentialSlot = "{credential}"

/// C28B: where a minted token is kept among the keys while a request is prepared.
func mintedKey(_ name: String) -> String { "mint:" + name }

extension BrokerPolicy {
    /// C28B, rule 1: the VM can't mint. Why `rule` could reach a minter's
    /// token request or one of its reserved paths, or nil.
    static func minterConflict(_ rule: Rule, _ mints: [String: Minter]) -> String? {
        for name in mints.keys.sorted() {
            let minter = mints[name]!
            let tokenSegments = minter.path.split(separator: "/").count
            let reaches = (couldStart(rule, with: minter.path) && rule.segments.count == tokenSegments)
                || minter.reserved.contains { couldStart(rule, with: $0) }
            guard reaches else { continue }
            if case .githubApp = minter.kind { return "\(rule.path) is the GitHub App's own endpoint, never a VM's" }
            return "\(rule.path) reaches the minter \(name)'s own endpoints, never a VM's"
        }
        return nil
    }

    /// Whether the rule's literal segments, or its parameters' allowed
    /// values, name `prefix` (compared without case). A parameter with any
    /// value isn't refused here, as v1 never did; the matcher refuses its
    /// requests to these paths.
    static func couldStart(_ rule: Rule, with prefix: String) -> Bool {
        let wanted = prefix.lowercased().split(separator: "/").map(String.init)
        for (index, part) in wanted.enumerated() {
            guard index < rule.segments.count else { return false }
            switch rule.segments[index] {
            case .literal(let text): if text.lowercased() != part { return false }
            case .parameter(let name):
                guard let allowed = rule.params[name], allowed.contains(where: { $0.lowercased() == part }) else { return false }
            case .tail, .credential: return false
            }
        }
        return true
    }
}

extension BrokerPolicy {
    static func parseGitHubApp(_ auth: [String: Any]) throws -> GitHubApp {
        guard let appId = auth["appId"] as? String, (1...64).contains(appId.utf8.count), appId.utf8.allSatisfy(isAlnum) else {
            throw PolicyError("auth.appId: the App's ID or client ID, 1-64 letters and digits")
        }
        guard let installation = jsonInteger(auth["installationId"]), (1...(1 << 53)).contains(installation) else {
            throw PolicyError("auth.installationId: a positive integer")
        }
        var repositories: [String]?
        if let raw = auth["repositories"] {
            guard let list = raw as? [String], (1...500).contains(list.count), Set(list).count == list.count,
                  list.allSatisfy({ (1...100).contains($0.utf8.count) && $0 != "." && $0 != ".."
                      && $0.utf8.allSatisfy { isAlnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f } })
            else { throw PolicyError("auth.repositories: 1-500 distinct repository names") }
            repositories = list
        }
        var permissions: [String: String]?
        if let raw = auth["permissions"] {
            guard let fields = raw as? [String: Any], (1...32).contains(fields.count) else {
                throw PolicyError("auth.permissions: 1-32 permissions")
            }
            var parsed: [String: String] = [:]
            for (name, level) in fields {
                guard (1...64).contains(name.utf8.count), name.utf8.allSatisfy({ (0x61...0x7a).contains($0) || $0 == 0x5f }),
                      let text = level as? String, ["read", "write", "admin"].contains(text)
                else { throw PolicyError("auth.permissions.\(name): read, write or admin") }
                parsed[name] = text
            }
            permissions = parsed
        }
        return GitHubApp(appId: appId, installationId: installation, repositories: repositories, permissions: permissions)
    }
}

/// C28B: unreserved URL characters (RFC 3986), for a minter's fixed paths.
func pathByteAllowed(_ byte: UInt8) -> Bool {
    isAlnum(byte) || byte == 0x2d || byte == 0x2e || byte == 0x5f || byte == 0x7e
}

func hexBytes(_ text: String) -> [UInt8]? {
    guard text.count % 2 == 0, text == text.lowercased() else { return nil }
    var bytes: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
        bytes.append(byte)
        index = next
    }
    return bytes
}
