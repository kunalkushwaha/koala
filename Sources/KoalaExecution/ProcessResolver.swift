import Foundation
import KoalaConfiguration
import KoalaWorker

public struct OCIProcessConfiguration: Equatable, Sendable {
    public let entrypoint: [String]?
    public let arguments: [String]?
    public let environment: [String]
    public let workingDirectory: String?
    public let user: String?

    public init(
        entrypoint: [String]? = nil, arguments: [String]? = nil,
        environment: [String] = [], workingDirectory: String? = nil,
        user: String? = nil
    ) {
        self.entrypoint = entrypoint; self.arguments = arguments
        self.environment = environment; self.workingDirectory = workingDirectory
        self.user = user
    }
}

/// An image's `/etc/passwd` (W10A). Lines that don't parse are skipped, as
/// the C library does; the first entry for a name wins.
public struct GuestPasswdDatabase: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let uid: UInt32
        public let gid: UInt32
        public let home: String
    }
    public static let maximumEntries = 10_000
    private let entries: [String: Entry]
    private let byUID: [UInt32: Entry]

    public init(data: Data) throws {
        guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw ProcessResolutionError.invalidUser }
        var parsed: [String: Entry] = [:], byUID: [UInt32: Entry] = [:]
        for line in text.split(separator: "\n").prefix(Self.maximumEntries) {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 7, !fields[0].isEmpty, fields[0].first != "#",
                  let uid = UInt32(fields[2]), let gid = UInt32(fields[3]),
                  parsed[String(fields[0])] == nil else { continue }
            let entry = Entry(name: String(fields[0]), uid: uid, gid: gid, home: String(fields[5]))
            parsed[entry.name] = entry
            if byUID[uid] == nil { byUID[uid] = entry }
        }
        entries = parsed; self.byUID = byUID
    }

    public func resolve(_ name: String) -> String? {
        entries[name].map { "\($0.uid):\($0.gid)" }
    }

    func entry(named name: String) -> Entry? { entries[name] }

    /// The first entry's home directory for `uid`, if it is absolute.
    func home(uid: UInt32) -> String? {
        guard let home = byUID[uid]?.home, home.first == "/" else { return nil }
        return home
    }
}

/// An image's `/etc/group` (W10A), parsed like `GuestPasswdDatabase`.
public struct GuestGroupDatabase: Equatable, Sendable {
    private let groups: [String: UInt32]

    public init(data: Data) throws {
        guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw ProcessResolutionError.invalidUser }
        var parsed: [String: UInt32] = [:]
        for line in text.split(separator: "\n").prefix(GuestPasswdDatabase.maximumEntries) {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4, !fields[0].isEmpty, fields[0].first != "#",
                  let gid = UInt32(fields[2]), parsed[String(fields[0])] == nil else { continue }
            parsed[String(fields[0])] = gid
        }
        groups = parsed
    }

    func gid(named name: String) -> UInt32? { groups[name] }
}

public enum ProcessResolutionError: Error, Equatable, Sendable {
    case emptyCommand
    case tooManyArguments
    case invalidArgument
    case tooManyEnvironmentEntries
    case invalidEnvironment
    case invalidWorkingDirectory
    case invalidUser
    case namedUserUnavailable
    case deadlineUnavailable
}

public struct AdditionalExecutionInput: Equatable, Sendable {
    public let runID: String
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: String?
    public let user: String?
    public let terminal: Bool
    public let timeoutSeconds: Int?

    public init(
        runID: String, arguments: [String], environment: [String: String] = [:],
        workingDirectory: String? = nil, user: String? = nil,
        terminal: Bool = false, timeoutSeconds: Int? = nil
    ) {
        self.runID = runID; self.arguments = arguments; self.environment = environment
        self.workingDirectory = workingDirectory; self.user = user
        self.terminal = terminal; self.timeoutSeconds = timeoutSeconds
    }
}

public enum ProcessResolver {
    public static let maximumArguments = 256
    public static let maximumEnvironmentEntries = 256
    public static let maximumArgumentBytes = 4096
    public static let maximumArgumentTotalBytes = 64 << 10
    public static let maximumEnvironmentValueBytes = 16_384
    public static let maximumEnvironmentTotalBytes = 256 << 10

    /// `broker` is the run's broker-grant environment (B01A2b, non-secret).
    /// Precedence, lowest first: image, broker, spec `process.environment`;
    /// environment-mode secrets are applied by the worker above all of these.
    public static func primary(
        image: OCIProcessConfiguration, overrides: VMProcess,
        users: GuestPasswdDatabase? = nil, groups: GuestGroupDatabase? = nil,
        broker: [String: String] = [:]
    ) throws -> WorkerExecutionSpec {
        let entrypoint = overrides.entrypoint ?? image.entrypoint ?? []
        let arguments = overrides.arguments ?? image.arguments ?? []
        let argv = entrypoint + arguments
        guard !argv.isEmpty else { throw ProcessResolutionError.emptyCommand }
        var environment = try imageEnvironment(image.environment)
        for (key, value) in broker { environment[key] = value }
        for (key, value) in overrides.environment ?? [:] { environment[key] = value }
        return try resolved(
            argv: argv, environment: environment,
            cwd: overrides.workingDirectory ?? nonempty(image.workingDirectory) ?? "/",
            user: overrides.user ?? nonempty(image.user),
            terminal: overrides.terminal ?? false, users: users, groups: groups,
            maximumArguments: maximumArguments)
    }

    /// Precedence for `exec`, lowest first: image, broker, the request's own.
    public static func additional(
        image: OCIProcessConfiguration, request: AdditionalExecutionInput,
        users: GuestPasswdDatabase? = nil, groups: GuestGroupDatabase? = nil,
        broker: [String: String] = [:]
    ) throws -> WorkerExecutionSpec {
        var environment = try imageEnvironment(image.environment)
        for (key, value) in broker { environment[key] = value }
        for (key, value) in request.environment { environment[key] = value }
        return try resolved(
            argv: request.arguments, environment: environment,
            cwd: request.workingDirectory ?? nonempty(image.workingDirectory) ?? "/",
            user: request.user ?? nonempty(image.user), terminal: request.terminal,
            users: users, groups: groups, maximumArguments: maximumArguments)
    }

    private static func resolved(
        argv: [String], environment: [String: String], cwd: String,
        user: String?, terminal: Bool, users: GuestPasswdDatabase?,
        groups: GuestGroupDatabase?, maximumArguments: Int
    ) throws -> WorkerExecutionSpec {
        guard !argv.isEmpty else { throw ProcessResolutionError.emptyCommand }
        guard argv.count <= maximumArguments else {
            throw ProcessResolutionError.tooManyArguments
        }
        guard argv.allSatisfy({ !$0.isEmpty && !$0.contains("\0")
            && $0.utf8.count <= maximumArgumentBytes }),
              argv.reduce(0, { $0 + $1.utf8.count }) <= maximumArgumentTotalBytes else {
            throw ProcessResolutionError.invalidArgument
        }
        guard environment.count <= maximumEnvironmentEntries else {
            throw ProcessResolutionError.tooManyEnvironmentEntries
        }
        guard environment.allSatisfy({ key, value in
            !key.isEmpty && key.utf8.count <= 256 && !key.contains("=")
                && !key.contains("\0") && !value.contains("\0")
                && value.utf8.count <= maximumEnvironmentValueBytes
        }), environment.reduce(0, {
            $0 + $1.key.utf8.count + $1.value.utf8.count
        }) <= maximumEnvironmentTotalBytes else {
            throw ProcessResolutionError.invalidEnvironment
        }
        guard cwd.first == "/", !cwd.contains("\0"), cwd.utf8.count <= 4096 else {
            throw ProcessResolutionError.invalidWorkingDirectory
        }
        let identity = try resolveUser(user, users: users, groups: groups)
        var environment = environment
        // W10A: as Docker does, HOME comes from the user's passwd entry when
        // nothing sets it; /root for uid 0, else /. Only within the limits, so
        // a request that was valid stays valid.
        if environment["HOME"] == nil, environment.count < maximumEnvironmentEntries {
            let uid = identity.flatMap { UInt32($0.split(separator: ":")[0]) } ?? 0
            let home = users?.home(uid: uid) ?? (uid == 0 ? "/root" : "/")
            let total = environment.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
            if home.utf8.count <= maximumEnvironmentValueBytes, !home.contains("\0"),
               total + 4 + home.utf8.count <= maximumEnvironmentTotalBytes {
                environment["HOME"] = home
            }
        }
        return WorkerExecutionSpec(
            argv: argv, environment: environment, cwd: cwd,
            user: identity, terminal: terminal)
    }

    private static func imageEnvironment(_ entries: [String]) throws -> [String: String] {
        guard entries.count <= maximumEnvironmentEntries else {
            throw ProcessResolutionError.tooManyEnvironmentEntries
        }
        var result: [String: String] = [:]
        for entry in entries {
            guard let separator = entry.firstIndex(of: "=") else {
                throw ProcessResolutionError.invalidEnvironment
            }
            let key = String(entry[..<separator])
            let value = String(entry[entry.index(after: separator)...])
            guard !key.isEmpty, result.count < maximumEnvironmentEntries || result[key] != nil else {
                throw ProcessResolutionError.tooManyEnvironmentEntries
            }
            result[key] = value
        }
        return result
    }

    /// Docker's forms: `uid`, `uid:gid`, `name`, `name:group`, `uid:group`
    /// and `name:gid` (W10A). A name's primary gid comes from passwd; a group
    /// part replaces it. `root` is 0 (and group `root` is 0) when the image's
    /// files don't list it.
    private static func resolveUser(
        _ selector: String?, users: GuestPasswdDatabase?, groups: GuestGroupDatabase?
    ) throws -> String? {
        guard let selector = nonempty(selector) else { return nil }
        guard !selector.contains("\0"), selector.utf8.count <= 256 else {
            throw ProcessResolutionError.invalidUser
        }
        let fields = selector.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(fields.count), fields.allSatisfy({ !$0.isEmpty }) else {
            throw ProcessResolutionError.invalidUser
        }
        let uid: UInt32, primaryGID: UInt32
        if let number = UInt32(fields[0]) {
            uid = number; primaryGID = 0
        } else if let entry = users?.entry(named: fields[0]) {
            uid = entry.uid; primaryGID = entry.gid
        } else if fields[0] == "root" {
            uid = 0; primaryGID = 0
        } else {
            throw users == nil ? ProcessResolutionError.namedUserUnavailable
                               : ProcessResolutionError.invalidUser
        }
        guard fields.count == 2 else {
            return UInt32(fields[0]) != nil ? fields[0] : "\(uid):\(primaryGID)"
        }
        let gid: UInt32
        if let number = UInt32(fields[1]) {
            gid = number
        } else if let named = groups?.gid(named: fields[1]) {
            gid = named
        } else if fields[1] == "root" {
            gid = 0
        } else {
            throw groups == nil ? ProcessResolutionError.namedUserUnavailable
                                : ProcessResolutionError.invalidUser
        }
        return "\(uid):\(gid)"
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
