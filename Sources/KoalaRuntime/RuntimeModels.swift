import Foundation
import KoalaManager
import KoalaWorker

public enum RuntimeProcessError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidConfiguration(String)
    case unsafeRuntimePath(String)
    case codeIdentity(String)
    case process(String)

    public var description: String {
        switch self {
        case .invalidConfiguration(let value): "invalid runtime configuration: \(value)"
        case .unsafeRuntimePath(let value): "unsafe runtime path: \(value)"
        case .codeIdentity(let value): "worker code identity failed: \(value)"
        case .process(let value): "worker process failed: \(value)"
        }
    }
}

public struct ProductionWorkerRuntimeConfiguration: Sendable, Equatable {
    public let runtimeRoot: URL
    public let executable: URL
    public let codeIdentifier: String

    public init(runtimeRoot: URL, executable: URL, codeIdentifier: String) {
        self.runtimeRoot = runtimeRoot
        self.executable = executable
        self.codeIdentifier = codeIdentifier
    }
}

public protocol WorkerLaunchPlanResolving: Sendable {
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan
}

public protocol WorkerExecutableVerifying: Sendable {
    func verify(executable: URL, identifier: String) throws
}

public protocol WorkerProcessIdentityReading: Sendable {
    func identity(pid: Int32) throws -> String?
}

public struct RuntimeProcessRecord: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let runID: String
    public let workerInstanceID: String
    public let pid: Int32
    public let processStartIdentity: String

    public init(
        runID: String, workerInstanceID: String, pid: Int32,
        processStartIdentity: String
    ) {
        self.schemaVersion = 1
        self.runID = runID
        self.workerInstanceID = workerInstanceID
        self.pid = pid
        self.processStartIdentity = processStartIdentity
    }
}

public struct RuntimeLayout: Sendable, Equatable {
    public let root: URL
    public let runID: String

    public init(root: URL, runID: String) throws {
        guard Self.validIdentity(runID) else {
            throw RuntimeProcessError.invalidConfiguration("run identity")
        }
        self.root = root.standardizedFileURL
        self.runID = runID
    }

    public var directory: URL { root.appendingPathComponent(runID, isDirectory: true) }
    public var plan: URL { directory.appendingPathComponent("plan.json") }
    public var bootstrap: URL { directory.appendingPathComponent("bootstrap.json") }
    public var secret: URL { directory.appendingPathComponent("reconnect.secret") }
    public var journal: URL { directory.appendingPathComponent("events.jsonl") }
    public var serial: URL { directory.appendingPathComponent("serial.log") }
    public var lease: URL { directory.appendingPathComponent("disk.lease") }
    public var process: URL { directory.appendingPathComponent("process.json") }
    public var socket: URL { directory.appendingPathComponent("control.sock") }
    public var executionSocket: URL { directory.appendingPathComponent("execution.sock") }
    public var streamSocket: URL { directory.appendingPathComponent("stream.sock") }
    public var sandboxProfile: URL { directory.appendingPathComponent("sandbox.sb") }
    /// The worker's standard error; it is written only on fatal startup errors.
    public var workerStandardError: URL { directory.appendingPathComponent("worker.stderr") }
    public var temporaryDirectory: URL {
        directory.appendingPathComponent("tmp", isDirectory: true)
    }

    private static func validIdentity(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128,
              let first = value.utf8.first,
              (first >= 48 && first <= 57) || (first >= 65 && first <= 90)
                || (first >= 97 && first <= 122) else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90)
                || ($0 >= 97 && $0 <= 122) || [45, 46, 58, 95].contains($0)
        }
    }
}
