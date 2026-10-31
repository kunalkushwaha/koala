import Crypto
import KoalaSystem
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
    /// The `secret-input` write deadline (W06B1).
    public let secretDeliveryDeadline: Duration
    /// Testing only: a pause before the secret write begins.
    public let secretDeliveryDelay: Duration
    /// L07C, testing only: the Linux worker's seccomp allow-list instead of
    /// the learned one (scripts/learn-worker-syscalls.sh passes every name).
    public let workerSyscalls: [String]?
    /// L07D, Linux: the pinned `cloud-hypervisor` and `virtiofsd`; by default
    /// beside the worker's executable (`libexec/koala`, L09).
    public let cloudHypervisor: URL
    public let virtiofsd: URL
    /// L07E2, Linux: koala-confine, by default beside the worker's executable.
    public let koalaConfine: URL
    /// L07F2, Linux: `koala-net`, a networked VM's vhost-user device; by
    /// default beside the worker's executable, where the installer puts it.
    public let koalaNet: URL

    public init(runtimeRoot: URL, executable: URL, codeIdentifier: String,
                secretDeliveryDeadline: Duration = .seconds(10),
                secretDeliveryDelay: Duration = .zero, workerSyscalls: [String]? = nil,
                cloudHypervisor: URL? = nil, virtiofsd: URL? = nil, koalaConfine: URL? = nil,
                koalaNet: URL? = nil) {
        self.runtimeRoot = runtimeRoot
        self.executable = executable
        self.codeIdentifier = codeIdentifier
        self.secretDeliveryDeadline = secretDeliveryDeadline
        self.secretDeliveryDelay = secretDeliveryDelay
        self.workerSyscalls = workerSyscalls
        let tools = executable.deletingLastPathComponent()
        self.cloudHypervisor = cloudHypervisor ?? tools.appendingPathComponent("cloud-hypervisor")
        self.virtiofsd = virtiofsd ?? tools.appendingPathComponent("virtiofsd")
        self.koalaConfine = koalaConfine ?? tools.appendingPathComponent("koala-confine")
        self.koalaNet = koalaNet ?? tools.appendingPathComponent("koala-net")
    }
}

public protocol WorkerLaunchPlanResolving: Sendable {
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan
    /// Removes the per-run scratch this resolver created, if any.
    func removeScratch(runID: String) async
    /// Removes scratch of every run not in `keeping`.
    func reconcileScratch(keeping runIDs: Set<String>) async
}

extension WorkerLaunchPlanResolving {
    public func removeScratch(runID: String) async {}
    public func reconcileScratch(keeping runIDs: Set<String>) async {}
}

/// Deletes per-run scratch directories conservatively: no-follow opens, only
/// the resolver's known clone names are unlinked, and any unexpected entry
/// keeps the directory in place.
public enum RunScratchRemover {
    public static let knownNames = [
        "workload-root.ext4", "runtime-root.ext4", "control-writable.ext4",
    ]

    /// Returns true when the run's scratch directory no longer exists.
    @discardableResult
    public static func remove(root: URL, runID: String) -> Bool {
        guard (try? RuntimeLayout(root: root, runID: runID)) != nil else { return false }
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return false }
        defer { close(rootFD) }
        let runFD = openat(rootFD, runID, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runFD >= 0 else { return errno == ENOENT }
        var status = stat()
        guard fstat(runFD, &status) == 0, status.st_uid == geteuid() else {
            close(runFD); return false
        }
        for name in knownNames {
            var entry = stat()
            guard fstatat(runFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            guard entry.st_mode & S_IFMT == S_IFREG else { continue }
            _ = unlinkat(runFD, name, 0)
        }
        close(runFD)
        return unlinkat(rootFD, runID, AT_REMOVEDIR) == 0
    }

    /// Run identifiers that currently have a scratch directory.
    public static func runIDs(root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { (try? RuntimeLayout(root: root, runID: $0)) != nil }
    }
}

/// C18: deletes a terminated run's directory under the runtime root, and its
/// Cloud Hypervisor directory, conservatively: no-follow opens, the run
/// directory owned by this user, only the runtime's own names unlinked (each
/// a regular file or a socket) and the worker's `tmp` tree, and any other
/// entry keeps the directory (a fault build's marker, or anything
/// unexpected). The hypervisor directory is removed as a tree: once the
/// run's processes are reaped, what a killed worker left there (its
/// launchers, the VM's sockets) is the runtime's own.
public enum RunDirectoryRemover {
    public static let knownNames = [
        "plan.json", "bootstrap.json", "reconnect.secret", "events.jsonl", "serial.log", "console.log",
        "disk.lease", "process.json", "control.sock", "execution.sock", "stream.sock", "sandbox.sb",
        "worker.stderr",
    ]

    /// Returns true when the run's directory no longer exists.
    @discardableResult
    public static func remove(root: URL, runID: String) -> Bool {
        guard let layout = try? RuntimeLayout(root: root, runID: runID) else { return false }
        let rootFD = open(layout.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return false }
        defer { close(rootFD) }
        let runFD = openat(rootFD, runID, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runFD >= 0 else { return errno == ENOENT }
        var status = stat()
        guard fstat(runFD, &status) == 0, status.st_uid == geteuid() else {
            close(runFD); return false
        }
        for name in knownNames {
            var entry = stat()
            guard fstatat(runFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = entry.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFSOCK else { continue }
            _ = unlinkat(runFD, name, 0)
        }
        _ = removeTree(runFD, "tmp")  // the worker's TMPDIR
        close(runFD)
        let parent = layout.hypervisorDirectory.deletingLastPathComponent()
        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if parentFD >= 0 {
            _ = removeTree(parentFD, layout.hypervisorDirectory.lastPathComponent)
            close(parentFD)
        }
        return unlinkat(rootFD, runID, AT_REMOVEDIR) == 0
    }

    /// Removes `name` under the directory `parentFD` and everything below it,
    /// never following a link (a link is unlinked itself), entering only
    /// directories owned by this user, at most `depth` levels down. True when
    /// `name` no longer exists.
    @discardableResult
    static func removeTree(_ parentFD: Int32, _ name: String, depth: Int = 8) -> Bool {
        var status = stat()
        guard fstatat(parentFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard status.st_mode & S_IFMT == S_IFDIR else { return unlinkat(parentFD, name, 0) == 0 }
        guard depth > 0, status.st_uid == geteuid() else { return false }
        let directoryFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { return false }
        var names: [String] = []
        if let stream = fdopendir(directoryFD) {
            while let entry = readdir(stream) {
                let child = withUnsafePointer(to: entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                if child != "." && child != ".." { names.append(child) }
            }
            let childFD = dup(dirfd(stream))
            closedir(stream)
            guard childFD >= 0 else { return false }
            for child in names { _ = removeTree(childFD, child, depth: depth - 1) }
            close(childFD)
        } else {
            close(directoryFD)
            return false
        }
        return unlinkat(parentFD, name, AT_REMOVEDIR) == 0
    }

    /// Run identifiers that currently have a directory under the runtime root.
    public static func runIDs(root: URL) -> [String] {
        RunScratchRemover.runIDs(root: root)
    }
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
    /// L07D, Linux: Cloud Hypervisor's runtime root for this run. Its sockets
    /// are `<this>/<36-character VM id>/vsock.sock_268435456` and must fit in
    /// 108 bytes, so it is short and beside the runtime root, not in the run
    /// directory: `<runtime root's parent>/c/<8 hex of the run id>`.
    public var hypervisorDirectory: URL {
        let tag = SHA256.hash(data: Data(runID.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return root.deletingLastPathComponent().appendingPathComponent("c", isDirectory: true)
            .appendingPathComponent(tag, isDirectory: true)
    }
    /// The longest Cloud Hypervisor socket path under `hypervisorDirectory`.
    public var longestHypervisorSocketPath: Int {
        hypervisorDirectory.path.utf8.count + 1 + 36 + "/vsock.sock_268435456".utf8.count
    }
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
