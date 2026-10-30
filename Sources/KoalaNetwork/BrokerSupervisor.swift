import Foundation
import KoalaBroker
import KoalaCore
import KoalaSystem
#if !canImport(Darwin)
import KoalaHTTPClient
#endif
#if canImport(Darwin)
import KoalaSandboxSupport
#endif

// B01A2b: the manager's side of koala-broker. One App-Sandboxed broker per
// manager, started on first use. The manager keeps the broker end of every
// live run's channel: the socket outlives a broker crash, so after a restart
// each run is re-attached with the same socket and koala-net's FD 5 never
// changes (no rebind protocol).

public struct BrokerHostConfiguration: Sendable, Equatable {
    /// `…/KoalaBroker.app/Contents/MacOS/koala-broker`.
    public let helper: String
    /// Manager-owned policy files (mode 0600), pushed to the broker.
    public let policies: String
    /// The audit log, opened by the manager and inherited as FD 4.
    public let audit: String
    /// The broker's stderr.
    public let diagnostics: String
    /// B01A2c: disabled policy names (JSON array), so a disable survives a
    /// broker restart.
    public var disabled: String { (policies as NSString).deletingLastPathComponent + "/disabled.json" }

    /// L06D3a (Linux): the broker's own credential store, its root and its
    /// key file, each in a directory nothing else uses. Absent: the broker's
    /// credential calls refuse.
    public let credentialRoot: String?
    public let credentialKey: String?
    /// L08F3 (Linux): the broker's `sha256:` identity; when set, the file is
    /// checked against it before each start (ExecutableIdentity).
    public let helperIdentifier: String?

    public init(helper: String, policies: String, audit: String, diagnostics: String,
                credentialRoot: String? = nil, credentialKey: String? = nil, helperIdentifier: String? = nil) {
        self.helper = helper; self.policies = policies; self.audit = audit; self.diagnostics = diagnostics
        self.credentialRoot = credentialRoot; self.credentialKey = credentialKey
        self.helperIdentifier = helperIdentifier
    }
}

public enum BrokerHostError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The broker could not be started, verified or reached.
    case unavailable(String)
    /// The broker refused the attach (an unknown or disabled policy, or
    /// limits that loosen the policy): the run must not start.
    case refused(grant: String?, code: String, reason: String?)

    public var description: String {
        switch self {
        case .unavailable(let reason): "koala-broker unavailable: \(reason)"
        case .refused(let grant, let code, let reason):
            "broker grant \(grant ?? "?") refused: \(code)" + (reason.map { " (\($0))" } ?? "")
        }
    }
}

/// What the manager attaches for one run.
public struct BrokerAttachment: Sendable {
    /// The helper's end of the channel; the caller passes it to koala-net
    /// (FD 5) and then closes its copy.
    public let helperEnd: Int32
    /// Guest environment from the grants' policies (non-secret).
    public let environment: [String: String]
}

/// C06A-style confinement for koala-broker: the App Sandbox and outbound
/// networking only.
public enum BrokerConfinement {
    public static let identifier = "dev.koala.broker"
    public static let allowedEntitlements: Set<String> = [
        NetworkHelperConfinement.appSandbox, "com.apple.security.network.client",
    ]

    @Sendable public static func verify(pid: pid_t) throws {
        #if canImport(Darwin)
        let signing = try NetworkHelperConfinement.signing(pid: pid)
        try check(identifier: signing.identifier, entitlements: signing.entitlements,
                  sandboxed: koala_sandbox_is_sandboxed(pid) == 1)
        #else
        // L04B4: started confined (BrokerProfile), and the broker checked that
        // itself before serving; the supervisor checks it too.
        guard isConfinedChild(pid: pid) else {
            throw refused("the process has no Koala confinement (no_new_privs and its seccomp filter)")
        }
        #endif
    }

    static func check(identifier observed: String?, entitlements: [String: Any], sandboxed: Bool) throws {
        guard observed == identifier else { throw refused("signing identifier \(observed ?? "none")") }
        guard entitlements[NetworkHelperConfinement.appSandbox] as? Bool == true else {
            throw refused("no App Sandbox entitlement")
        }
        let extra = Set(entitlements.keys).subtracting(allowedEntitlements)
        guard extra.isEmpty else { throw refused("unexpected entitlements \(extra.sorted())") }
        guard sandboxed else { throw refused("the process is not sandboxed") }
    }

    private static func refused(_ reason: String) -> BrokerHostError {
        .unavailable("koala-broker is not confined: \(reason)")
    }
}

public actor BrokerSupervisor {
    private struct Live {
        let vm: String
        let run: String
        let grants: [[String: Any]]
        /// The manager's reference to the broker end of the run's channel.
        let brokerEnd: Int32
        let environment: [String: String]
    }

    public nonisolated let configuration: BrokerHostConfiguration
    /// The broker channel's socket type, as koala-net expects it
    /// (`contract.BrokerChannelSocketType`): a Linux datagram pair never
    /// reports the peer's close to a blocked read (L01A amendment 3).
    static let channelSocketType: Int32 = {
        #if canImport(Darwin)
        LibC.datagramSocket
        #else
        LibC.sequencedPacketSocket
        #endif
    }()
    private let verify: @Sendable (pid_t) throws -> Void
    private var pid: pid_t = 0
    private let confineSpawn: Bool
    private let spawnSyscalls: [String]?
    private var control: Int32 = -1
    private var runs: [String: Live] = [:]
    /// Live runs the restarted broker refused (for example, their policy was
    /// removed meanwhile); retried on each check and after policy changes.
    private var unattached: Set<String> = []
    private var failures = 0
    private var nextStart = Date.distantPast
    /// L06D3c (Linux): the upstream TCP ports the running broker's sandbox
    /// allows, from the policies it was started with.
    private var allowedPorts: Set<UInt16> = []
    public private(set) var restarts = 0

    public init(configuration: BrokerHostConfiguration,
                verify: @escaping @Sendable (pid_t) throws -> Void = BrokerConfinement.verify) {
        self.configuration = configuration
        self.verify = verify
        self.confineSpawn = true
        self.spawnSyscalls = nil
    }

    /// L04B4: on Linux the broker starts confined; test stand-ins (scripts)
    /// start without it, and learning runs pass every syscall.
    @_spi(Testing) public init(configuration: BrokerHostConfiguration,
                               verify: @escaping @Sendable (pid_t) throws -> Void,
                               confineSpawn: Bool, spawnSyscalls: [String]? = nil) {
        self.configuration = configuration
        self.verify = verify
        self.confineSpawn = confineSpawn
        self.spawnSyscalls = spawnSyscalls
    }

    public var running: Bool { pid > 0 }
    public var pidForTesting: pid_t { pid }
    public var allowedPortsForTesting: [UInt16] { allowedPorts.sorted() }

    // MARK: Runs

    /// Attaches a run's broker grants. On success the manager holds the
    /// broker end; the returned helper end goes to koala-net.
    public func attach(vmID: String, runID: String, grants: [NetworkBrokerGrant]) throws -> BrokerAttachment {
        do {
            return try attachOnce(vmID: vmID, runID: runID, grants: grants)
        } catch BrokerHostError.unavailable where pid == 0 {
            // S04A2B3b: the broker died during the attach; a fresh one is
            // tried once. A refusal is an answer and is never retried.
            return try attachOnce(vmID: vmID, runID: runID, grants: grants)
        }
    }

    private func attachOnce(vmID: String, runID: String, grants: [NetworkBrokerGrant]) throws -> BrokerAttachment {
        try ensureRunning()
        deliverFault()
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, Self.channelSocketType, 0, &pair) == 0 else {
            throw BrokerHostError.unavailable("channel socketpair (\(errno))")
        }
        for descriptor in pair {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            #if canImport(Darwin)
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
        }
        let grantObjects: [[String: Any]] = grants.map { grant in
            var object: [String: Any] = ["name": grant.name, "policy": grant.policy]
            if !grant.limits.isEmpty { object["limits"] = grant.limits }
            return object
        }
        let reply: [String: Any]
        do {
            reply = try request(["op": "attach", "vm": vmID, "run": runID, "grants": grantObjects], descriptor: pair[1])
        } catch {
            pair.forEach { close($0) }
            throw error
        }
        guard reply["ok"] as? Bool == true else {
            pair.forEach { close($0) }
            throw BrokerHostError.refused(grant: reply["policy"] as? String, code: reply["code"] as? String ?? "refused",
                                          reason: reply["reason"] as? String)
        }
        var environment: [String: String] = [:]
        for grant in grants {
            for (key, value) in (reply["environment"] as? [String: [String: String]])?[grant.name] ?? [:] {
                environment[key] = value
            }
        }
        runs[runID] = Live(vm: vmID, run: runID, grants: grantObjects, brokerEnd: pair[1], environment: environment)
        return BrokerAttachment(helperEnd: pair[0], environment: environment)
    }

    /// Detaches a run (idempotent) and releases the manager's channel end.
    public func detach(runID: String) {
        unattached.remove(runID)
        guard let live = runs.removeValue(forKey: runID) else { return }
        deliverFault()
        if pid > 0 { _ = try? request(["op": "detach", "vm": live.vm, "run": live.run]) }
        close(live.brokerEnd)
    }

    public func environment(runID: String) -> [String: String] { runs[runID]?.environment ?? [:] }

    // MARK: Supervision

    /// Called from the manager's tick: notices a dead broker and, while runs
    /// need it, restarts it (with backoff) and re-attaches every live run with
    /// its existing channel. Returns the runs that could not be re-attached.
    @discardableResult
    public func check(now: Date = Date()) -> [String] {
        if pid > 0 {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { markDead(reaped: true) }
        }
        if pid > 0 {
            deliverFault()
            // A running broker: retry any run it refused earlier.
            return reattach(unattached.sorted())
        }
        guard !runs.isEmpty, now >= nextStart else { return [] }
        do {
            try start()
        } catch {
            return []
        }
        restarts += 1
        return reattach(runs.keys.sorted())
    }

    /// Attaches live runs again with their existing channels; returns the
    /// runs newly refused (all refused runs are kept for a later retry).
    private func reattach(_ runIDs: [String]) -> [String] {
        var lost: [String] = []
        for runID in runIDs {
            guard let live = runs[runID] else { unattached.remove(runID); continue }
            let reply = try? request(["op": "attach", "vm": live.vm, "run": live.run, "grants": live.grants,
                                      "reattach": true], descriptor: live.brokerEnd)
            if reply?["ok"] as? Bool == true {
                unattached.remove(runID)
            } else if unattached.insert(runID).inserted {
                lost.append(runID)  // reported once, then retried quietly
            }
        }
        return lost
    }

    /// Re-reads the policy directory and pushes it (also after credential
    /// changes). Returns the broker's per-policy errors.
    @discardableResult
    public func pushPolicies() throws -> [String] {
        guard pid > 0 else { return [] }
        #if !canImport(Darwin)
        // L06D3c (user decision, 2026-10-21): the sandbox allows only the
        // ports the policies name, fixed when the broker starts. A policy
        // that names a new port needs a broker with the wider list: its
        // in-flight requests end with 503 policy_changed, then it restarts
        // and every live run is attached again. Fewer ports need no restart.
        if confineSpawn, !Set(Self.neededPorts(directory: configuration.policies)).isSubset(of: allowedPorts) {
            _ = try? request(["op": "cancel-all"])
            // B01F2 (the user, 2026-10-30): a restart Koala chooses keeps the
            // refusals `koala policy suggest` reads; a failed read loses them.
            let refused = try? request(["op": "refusals"])
            stop()
            try start()
            if let refused, let policies = refused["policies"] {
                _ = try? request(["op": "refusals-restore", "since": refused["since"] ?? NSNull(), "policies": policies])
            }
            restarts += 1
            _ = reattach(runs.keys.sorted())
        }
        #endif
        let reply = try request(["op": "policies", "items": try policyItems()])
        _ = reattach(unattached.sorted())  // a policy that came back serves its runs again
        return reply["errors"] as? [String] ?? []
    }

    /// B01A2b2 (#218): reads every policy's credential again, starting the
    /// broker if needed (a start pushes the policies), and returns the
    /// policies that didn't load, with their reasons.
    public func checkPolicies() throws -> [String: String] {
        let before = pid
        try ensureRunning()  // starts a stopped or dead broker
        if pid == before { _ = try pushPolicies() }  // it was running: read them again
        return try notLoaded() ?? [:]
    }

    /// B01F2: what the running broker refused under `policy` (memory only);
    /// nil when it isn't running (reading doesn't start it).
    public func refusals(policy: String) throws -> Data? {
        guard pid > 0 else { return nil }
        return try JSONSerialization.data(withJSONObject: try request(["op": "refusals", "policy": policy]))
    }

    /// The running broker's last reasons by policy; nil when it isn't running
    /// (listing doesn't start it).
    public func notLoaded() throws -> [String: String]? {
        guard pid > 0 else { return nil }
        return try request(["op": "status"])["notLoaded"] as? [String: String] ?? [:]
    }

    // MARK: Policies (B01A2c)

    /// The persisted disabled set.
    public func disabledPolicies() -> [String] {
        guard let data = FileManager.default.contents(atPath: configuration.disabled),
              let names = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return names.filter { validName($0) }.sorted()
    }

    /// Disables or enables a policy: persisted first, then applied to a
    /// running broker (which cancels the policy's in-flight requests on
    /// disable). Returns how many requests were cancelled.
    public func setEnabled(_ name: String, _ enabled: Bool) throws -> Int {
        var names = Set(disabledPolicies())
        if enabled { names.remove(name) } else { names.insert(name) }
        let data = try JSONSerialization.data(withJSONObject: names.sorted())
        let temporary = configuration.disabled + ".tmp"
        guard FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary, configuration.disabled) == 0 else {
            throw BrokerHostError.unavailable("cannot record the disabled policies")
        }
        guard pid > 0 else { return 0 }
        let reply = try request(["op": enabled ? "enable" : "disable", "policy": name])
        return reply["cancelled"] as? Int ?? 0
    }

    /// Re-applies the persisted disabled set to a (re)started broker.
    private func applyDisabled() {
        for name in disabledPolicies() { _ = try? request(["op": "disable", "policy": name]) }
    }

    /// Passes a control request through (status, disable, enable, reload).
    public func passthrough(_ message: [String: Any]) throws -> [String: Any] {
        try ensureRunning()
        deliverFault()
        return try request(message)
    }

    /// The same, as JSON bytes, for callers outside the actor.
    public func passthrough(json: Data) throws -> Data {
        guard let message = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw BrokerHostError.unavailable("bad request")
        }
        return try JSONSerialization.data(withJSONObject: try passthrough(message))
    }

    public func stop() {
        if control >= 0 { close(control); control = -1 }
        if pid > 0 {
            var status: Int32 = 0
            for _ in 0..<40 where waitpid(pid, &status, WNOHANG) == 0 { usleep(50_000) }
            if waitpid(pid, &status, WNOHANG) == 0 { _ = kill(pid, SIGKILL); _ = waitpid(pid, &status, 0) }
            pid = 0
        }
    }

    // MARK: Faults (test builds only)

#if KOALA_FAULT_POINTS
    private var faultDeliveredTo: pid_t = 0

    /// S04A2B3b: the broker reads no files, so a `broker.` point armed in the
    /// manager's fault file is delivered over the control channel, once per
    /// broker process, and its marker claimed with that process's PID.
    private func deliverFault() {
        guard pid > 0, faultDeliveredTo != pid,
              let armed = FaultPoints.armedForChild(prefix: "broker."),
              (try? request(["op": "KOALA_FAULT_POINT", "point": armed.point]))?["ok"] as? Bool == true else { return }
        faultDeliveredTo = pid
        _ = FaultPoints.claim(marker: armed.marker, point: armed.point, pid: pid)
    }
#else
    @inline(__always) private func deliverFault() {}
#endif

    // MARK: Process

    private func ensureRunning() throws {
        if pid > 0 {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { markDead(reaped: true) } else { return }
        }
        try start()
        // S04A2B3b: a broker started while runs are live is a restart; they
        // are attached again, as check() does, or they would stay unserved.
        if !runs.isEmpty {
            restarts += 1
            _ = reattach(runs.keys.sorted())
        }
    }

    private func markDead(reaped: Bool = false) {
        if control >= 0 { close(control); control = -1 }
        // S04A2B3b: a broker whose control failed can't be used; it is ended
        // and reaped, never left a zombie.
        if pid > 0, !reaped {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                _ = kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        pid = 0
        failures += 1
        nextStart = Date().addingTimeInterval(min(30, pow(2, Double(min(failures, 5)) - 1)))
    }

    private func start() throws {
        let helper = configuration.helper
        if let identifier = configuration.helperIdentifier {
            do { try ExecutableIdentity.verify(path: helper, identifier: identifier) } catch {
                let reason = "koala-broker does not match its installed identity (\(error))"
                FileHandle.standardError.write(Data("[koala-manager] refused to start: \(reason)\n".utf8))
                throw BrokerHostError.unavailable(reason)
            }
        }
        var info = stat()
        guard lstat(helper, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o111 != 0 else {
            throw BrokerHostError.unavailable("unsafe or missing helper \(helper)")
        }
        try FileManager.default.createDirectory(
            atPath: (configuration.audit as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0 else { throw BrokerHostError.unavailable("control socketpair") }
        pair.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        #if canImport(Darwin)
        var noPipe: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif  // L01B4: Linux sends pass MSG_NOSIGNAL (writeNoSignal)
        var timeout = timeval(tv_sec: Self.controlSeconds, tv_usec: 0)
        setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(pair[0], SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let audit = open(configuration.audit, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        let stderr = open(configuration.diagnostics, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        defer {
            close(pair[1])
            for descriptor in [audit, stderr, null] where descriptor >= 0 { close(descriptor) }
        }
        guard audit >= 0, stderr >= 0, null >= 0 else {
            close(pair[0])
            throw BrokerHostError.unavailable("open broker files (\(errno))")
        }
        let map: [(source: Int32, target: Int32)] = [(null, 0), (null, 1), (stderr, 2), (pair[1], 3), (audit, 4)]
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        for (source, target) in map {
            posix_spawn_file_actions_adddup2(&actions, source, target)
        }
        #endif
        var arguments = [helper, "--audit-fd", "4"]
        #if !canImport(Darwin)
        // L06D3a: the broker's credential directories exist before it starts;
        // its sandbox grants them, not their parents.
        if let root = configuration.credentialRoot, let key = configuration.credentialKey {
            for directory in [root, (key as NSString).deletingLastPathComponent] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            arguments += ["--credentials", root, "--credential-key", key]
        }
        #endif
        var argv = arguments.map { strdup($0) as UnsafeMutablePointer<CChar>? }; argv.append(nil)
        defer { argv.compactMap { $0 }.forEach { free($0) } }
        // The sandbox container lives under HOME; nothing else is passed.
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        var envp: [UnsafeMutablePointer<CChar>?] = [strdup("HOME=" + home)]
        #if !canImport(Darwin)
        // L06G2: the manager's HTTPS proxy, for the relay (macOS's broker takes
        // the system's proxy settings through URLSession).
        for (name, value) in Self.proxyEnvironment() { envp.append(strdup(name + "=" + value)) }
        #endif
        envp.append(nil)
        defer { envp.compactMap { $0 }.forEach { free($0) } }
        var child: pid_t = 0
        #if canImport(Darwin)
        let result = posix_spawn(&child, helper, &actions, &attributes, &argv, &envp)
        #else
        // L01B4: the same descriptor map, with every other descriptor closed;
        // L04B4: confined, or not started at all.
        let result: Int32
        if confineSpawn {
            let credentials = configuration.credentialRoot.flatMap { root in
                configuration.credentialKey.map { (root: root, keyDirectory: ($0 as NSString).deletingLastPathComponent) }
            }
            let ports = Self.neededPorts(directory: configuration.policies)
            allowedPorts = Set(ports)
            var profile = spawnSyscalls.map {
                BrokerProfile.profile(helper: helper, credentials: credentials, tcpPorts: ports, syscalls: $0)
            } ?? BrokerProfile.profile(helper: helper, credentials: credentials, tcpPorts: ports)
            // L09F3: its own namespaces and a private /proc where the host allows them (its network stays).
            profile.namespaces = Namespaces.available ? .privateProc : .none
            result = spawnConfined(helper, argv, envp, map: map, confinement: profile, pid: &child)
        } else {
            result = spawnMapped(helper, argv, envp, map: map, pid: &child)
        }
        #endif
        guard result == 0 else {
            close(pair[0])
            throw BrokerHostError.unavailable("posix_spawn koala-broker (\(result))")
        }
        pid = child
        control = pair[0]
        do {
            // The first exchange proves the broker is up (and its sandbox is in
            // place: it is set up before main), then confinement is checked.
            _ = try request(["op": "policies", "items": try policyItems()])
            try verify(child)
            applyDisabled()
        } catch {
            stop()
            failures += 1
            nextStart = Date().addingTimeInterval(min(30, pow(2, Double(min(failures, 5)) - 1)))
            throw (error as? BrokerHostError) ?? BrokerHostError.unavailable("\(error)")
        }
        failures = 0
    }

    /// L06G2: the proxy variables the broker inherits (and only those).
    static func proxyEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [(String, String)] {
        ["HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy"].compactMap { name in environment[name].map { (name, $0) } }
    }

    /// The ports the broker's sandbox allows: its policies' upstreams and,
    /// when an HTTPS proxy is set (L06G2), the proxy's.
    static func neededPorts(directory: String,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> [UInt16] {
        var ports = Set(upstreamPorts(directory: directory))
        #if !canImport(Darwin)
        if let proxy = try? HTTPProxy.from(environment), let port = UInt16(exactly: proxy.port) { ports.insert(port) }
        #endif
        return ports.sorted()
    }

    /// L06D3c: the TCP ports the valid policies' upstreams use: an origin's
    /// port, else 443 for https and 80 for http (loopback only).
    static func upstreamPorts(directory: String) -> [UInt16] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        var ports: Set<UInt16> = []
        for name in names.prefix(64) {
            guard let policy = try? BrokerPolicy.load(directory: directory, name: name),
                  let port = UInt16(exactly: policy.origin.port ?? (policy.origin.scheme == "https" ? 443 : 80)) else { continue }
            ports.insert(port)
        }
        return ports.sorted()
    }

    /// Every valid policy file in the manager's directory, as sent to the
    /// broker. Files that fail the broker's own checks are skipped here and
    /// reported by the broker.
    private func policyItems() throws -> [[String: String]] {
        let directory = configuration.policies
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        var items: [[String: String]] = []
        for name in names.prefix(64) {
            guard (try? BrokerPolicy.load(directory: directory, name: name)) != nil,
                  let data = FileManager.default.contents(atPath: directory + "/" + name + ".json") else { continue }
            items.append(["name": name, "json": String(decoding: data, as: UTF8.self)])
        }
        return items
    }

    // MARK: Control protocol (4-byte length + JSON; one request at a time)

    /// B01A2b2 (#218): requests that read credentials may wait on a macOS
    /// approval prompt; the broker stops waiting at 45 s and answers. Killing
    /// it sooner took the prompt off the screen.
    static let keyReadingOps: Set<String> = ["policies", "reload", "credential-set"]
    static let keyReadingSeconds = 55
    static let controlSeconds = 10

    private func request(_ message: [String: Any], descriptor: Int32? = nil) throws -> [String: Any] {
        guard control >= 0 else { throw BrokerHostError.unavailable("not running") }
        let seconds = Self.keyReadingOps.contains(message["op"] as? String ?? "") ? Self.keyReadingSeconds : Self.controlSeconds
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let data = try JSONSerialization.data(withJSONObject: message)
        let size = UInt32(data.count)
        let frame = [UInt8(size >> 24), UInt8((size >> 16) & 0xff), UInt8((size >> 8) & 0xff), UInt8(size & 0xff)]
            + Array(data)
        guard sendWithDescriptor(control, frame, descriptor: descriptor) else {
            markDead()
            throw BrokerHostError.unavailable("control write failed")
        }
        guard let header = readExactly(4) else { markDead(); throw BrokerHostError.unavailable("control read failed") }
        let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        guard length <= 1 << 20, let body = readExactly(length),
              let reply = try? BoundedJSON.object(Data(body)) as? [String: Any] else {  // S02A2C: the broker's reply
            markDead()
            throw BrokerHostError.unavailable("bad control reply")
        }
        return reply
    }

    private func readExactly(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let got = bytes[offset...].withUnsafeMutableBytes { read(control, $0.baseAddress, $0.count) }
            if got <= 0 { return nil }
            offset += got
        }
        return bytes
    }
}
