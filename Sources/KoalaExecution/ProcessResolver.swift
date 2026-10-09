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

public struct GuestPasswdDatabase: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let uid: UInt32
        public let gid: UInt32
    }
    private let entries: [String: Entry]

    public init(data: Data) throws {
        guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw ProcessResolutionError.invalidUser }
        var parsed: [String: Entry] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty || line.first == "#" { continue }
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 7, !fields[0].isEmpty,
                  let uid = UInt32(fields[2]), let gid = UInt32(fields[3]),
                  parsed[String(fields[0])] == nil else {
                throw ProcessResolutionError.invalidUser
            }
            let name = String(fields[0])
            parsed[name] = Entry(name: name, uid: uid, gid: gid)
        }
        entries = parsed
    }

    public func resolve(_ name: String) -> String? {
        entries[name].map { "\($0.uid):\($0.gid)" }
    }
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
        users: GuestPasswdDatabase? = nil, broker: [String: String] = [:]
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
            terminal: overrides.terminal ?? false, users: users,
            maximumArguments: maximumArguments)
    }

    /// Precedence for `exec`, lowest first: image, broker, the request's own.
    public static func additional(
        image: OCIProcessConfiguration, request: AdditionalExecutionInput,
        users: GuestPasswdDatabase? = nil, broker: [String: String] = [:]
    ) throws -> WorkerExecutionSpec {
        var environment = try imageEnvironment(image.environment)
        for (key, value) in broker { environment[key] = value }
        for (key, value) in request.environment { environment[key] = value }
        return try resolved(
            argv: request.arguments, environment: environment,
            cwd: request.workingDirectory ?? nonempty(image.workingDirectory) ?? "/",
            user: request.user ?? nonempty(image.user), terminal: request.terminal,
            users: users, maximumArguments: maximumArguments)
    }

    private static func resolved(
        argv: [String], environment: [String: String], cwd: String,
        user: String?, terminal: Bool, users: GuestPasswdDatabase?,
        maximumArguments: Int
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
        return WorkerExecutionSpec(
            argv: argv, environment: environment, cwd: cwd,
            user: try resolveUser(user, users: users), terminal: terminal)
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

    private static func resolveUser(
        _ selector: String?, users: GuestPasswdDatabase?
    ) throws -> String? {
        guard let selector = nonempty(selector) else { return nil }
        guard !selector.contains("\0"), selector.utf8.count <= 256 else {
            throw ProcessResolutionError.invalidUser
        }
        let fields = selector.split(separator: ":", omittingEmptySubsequences: false)
        if fields.count <= 2, fields.allSatisfy({ !$0.isEmpty && UInt32($0) != nil }) {
            return fields.map(String.init).joined(separator: ":")
        }
        guard fields.count == 1 else { throw ProcessResolutionError.invalidUser }
        guard let users else { throw ProcessResolutionError.namedUserUnavailable }
        guard let resolved = users.resolve(selector) else {
            throw ProcessResolutionError.invalidUser
        }
        return resolved
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
