import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KoalaSystem
#if !canImport(Darwin)
import KoalaHTTPClient
#endif
#if canImport(Security)
import Security
#endif

// MARK: - Audit

public final class BrokerAudit: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle

    public init(path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PolicyError("audit: cannot open (\(errno))") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// An inherited, already open audit file (opened O_APPEND by the manager).
    public init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fcntl(descriptor, F_GETFL) & O_ACCMODE != O_RDONLY else {
            throw PolicyError("audit: descriptor \(descriptor) is not a writable file")
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Metadata only: never bodies, header values or query values.
    public func record(_ fields: [String: Any]) {
        var line = fields
        line["t"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        lock.withLock { handle.write(data + Data("\n".utf8)) }
    }
}

// MARK: - Policies and credentials

/// The loaded policies, their credentials and their enabled state.
final class PolicyStore: @unchecked Sendable {
    struct Entry {
        let policy: BrokerPolicy
        /// C28A: every key the policy names, by its local name.
        let credentials: [String: BrokerCredential]
    }

    /// The policy directory (host tests), or nil when the manager pushes
    /// policies over control (the App-Sandboxed production broker, B01A2b).
    let directory: String?
    let keychain: String?
    /// B01C1: `github-app` policies' minted tokens.
    let tokens = TokenCache()
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var disabled = Set<String>()
    private var pushed: [(name: String, data: Data)] = []
    /// B01A2b2: the last reload's reasons, by policy (`status` reports them).
    private var failures: [String: String] = [:]
    let reader: CredentialReader
    /// How long a reload waits for credential reads (an approval prompt).
    let readSeconds: Double

    init(directory: String?, keychain: String?, readSeconds: Double = 45,
         read: CredentialReader.Read? = nil) {
        self.directory = directory
        self.keychain = keychain
        self.readSeconds = readSeconds
        reader = CredentialReader(read: read ?? { name in
            Result { try BrokerCredential.load(name: name, keychain: keychain) }
        })
    }

    var lastFailures: [String: String] { lock.withLock { failures } }

    /// Replaces the pushed policy set, then reloads it.
    func install(_ items: [(name: String, data: Data)]) -> (changed: [String], loaded: [String], errors: [String]) {
        lock.withLock { pushed = items }
        return reload()
    }

    /// Re-reads the policies (the directory's `*.json`, or the pushed set) and
    /// their credentials; returns the names whose content or credential
    /// changed or that disappeared, and the per-policy errors.
    func reload() -> (changed: [String], loaded: [String], errors: [String]) {
        var next: [String: Entry] = [:]
        var errors: [String] = []
        var reasons: [String: String] = [:]
        let deadline = DispatchTime.now() + readSeconds
        func add(_ name: String, _ load: () throws -> BrokerPolicy) {
            do {
                let policy = try load()
                var credentials: [String: BrokerCredential] = [:]
                for (local, credential) in policy.keys.sorted(by: { $0.key < $1.key }) {
                    credentials[local] = try reader.credential(credential, deadline: deadline).get()
                }
                next[name] = Entry(policy: policy, credentials: credentials)
            } catch {
                errors.append("\(name): \(error)")
                reasons[name] = "\(error)"
            }
        }
        if let directory {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
            for name in names { add(name) { try BrokerPolicy.load(directory: directory, name: name) } }
        } else {
            for item in lock.withLock({ pushed }) {
                add(item.name) {
                    guard validName(item.name), item.data.count <= 64 * 1024 else { throw PolicyError("invalid pushed policy") }
                    let policy = try BrokerPolicy.parse(item.data)
                    guard policy.name == item.name else { throw PolicyError("name does not match") }
                    return policy
                }
            }
        }
        return lock.withLock {
            let changed = entries.keys.filter { name in
                guard let new = next[name] else { return true }
                let old = entries[name]!
                return new.policy != old.policy || new.credentials.mapValues(\.raw) != old.credentials.mapValues(\.raw)
            }
            entries = next
            failures = reasons
            for name in changed { tokens.discard(name) }
            return (changed.sorted(), next.keys.sorted(), errors)
        }
    }

    func entry(_ name: String) -> Entry? { lock.withLock { disabled.contains(name) ? nil : entries[name] } }
    /// A loaded policy whether or not it is disabled (re-attaching a live run
    /// after a broker restart: its requests are still refused while disabled).
    func loaded(_ name: String) -> Entry? { lock.withLock { entries[name] } }
    func exists(_ name: String) -> Bool { lock.withLock { entries[name] != nil } }
    func setEnabled(_ name: String, _ enabled: Bool) {
        lock.withLock { if enabled { disabled.remove(name) } else { disabled.insert(name) } }
        if !enabled { tokens.discard(name) }
    }
}

// MARK: - Attached runs

/// One in-flight guest connection, for cancellation.
final class Connection: @unchecked Sendable {
    let fd: Int32
    let policy: String
    private let lock = NSLock()
    /// Cancels the upstream transfer in flight (L06D3b: either transport's).
    private var cancelTransfer: (() -> Void)?
    private(set) var cancelReason: (Int, String)?

    init(fd: Int32, policy: String) { self.fd = fd; self.policy = policy }

    func attach(_ cancel: @escaping () -> Void) -> Bool {
        lock.withLock {
            if cancelReason != nil { return false }
            cancelTransfer = cancel
            return true
        }
    }

    var reason: (Int, String)? { lock.withLock { cancelReason } }

    private var closed = false

    /// Cancels the upstream task, or unblocks a guest read in progress. The
    /// shutdown happens under the lock, so it can never reach a descriptor
    /// number that `close()` has already released for reuse.
    func cancel(_ status: Int, _ code: String) {
        let pending = lock.withLock { () -> (() -> Void)? in
            if cancelReason == nil { cancelReason = (status, code) }
            if cancelTransfer == nil && !closed { shutdown(fd, Int32(SHUT_RD)) }
            return cancelTransfer
        }
        pending?()
    }

    /// Cuts the guest connection mid-response (both directions).
    func cutOff() { lock.withLock { if !closed { shutdown(fd, Int32(SHUT_RDWR)) } } }

    /// Closes the guest descriptor exactly once.
    func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            LibC.close(fd)
        }
    }
}

final class GrantState: @unchecked Sendable {
    let name: String
    let policy: String
    let limits: BrokerPolicy.Limits
    var bucket: Double
    var bucketTime = now()
    var active = 0
    var requests = 0
    var refused = 0

    init(name: String, policy: String, limits: BrokerPolicy.Limits) {
        self.name = name; self.policy = policy; self.limits = limits
        bucket = Double(limits.requestsPerMinute)
    }
}

final class AttachedRun: @unchecked Sendable {
    let vm: String
    let run: String
    let channel: Int32
    let grants: [String: GrantState]
    let lock = NSLock()
    var connections = Set<ObjectIdentifier>()
    var live: [ObjectIdentifier: Connection] = [:]
    var detached = false
    let connectionCap: Int

    init(vm: String, run: String, channel: Int32, grants: [String: GrantState]) {
        self.vm = vm; self.run = run; self.channel = channel; self.grants = grants
        connectionCap = grants.values.reduce(0) { $0 + $1.limits.concurrency } + 8
    }
}

// MARK: - Engine

public final class BrokerEngine: @unchecked Sendable {
    let store: PolicyStore
    let audit: BrokerAudit
    /// B01F2: what was refused, for `koala policy suggest` (memory only).
    let refusals = RefusalLog()
    private let lock = NSLock()
    private var runs: [String: AttachedRun] = [:]   // "vm/run"

    /// `policies` nil: the manager pushes them (`op: policies`). `audit` is
    /// a path (host tests) or an inherited descriptor (the sandboxed broker).
    public init(policies: String?, audit: BrokerAudit, keychain: String?) throws {
        store = PolicyStore(directory: policies, keychain: keychain)
        self.audit = audit
        watchLateReads()
        let result = store.reload()
        for error in result.errors { brokerLog("policy not loaded: \(error)") }
        brokerLog("ready policies=\(result.loaded.count)")
    }

    /// Host tests: a stand-in credential read and a short read deadline.
    init(store: PolicyStore, audit: BrokerAudit) {
        self.store = store
        self.audit = audit
        watchLateReads()
    }

    private let lateQueue = DispatchQueue(label: "dev.koala.broker.late-reads")

    /// B01A2b2: a credential read that finished after its reload stopped
    /// waiting (an approval given late) reloads the policies, as `reload`.
    private func watchLateReads() {
        store.reader.onLate { [weak self] in
            self?.lateQueue.async { [weak self] in _ = self?.applyReload("reload", store: { $0.reload() }) }
        }
    }

    /// Reloads through `load`, then logs each policy that didn't load,
    /// cancels changed policies' requests and writes the audit line (the
    /// failed policies' names, not their reasons).
    func applyReload(_ event: String, store load: (PolicyStore) -> (changed: [String], loaded: [String], errors: [String]))
        -> (loaded: [String], errors: [String], cancelled: Int) {
        let result = load(store)
        for error in result.errors { brokerLog("policy not loaded: \(error)") }
        var cancelled = 0
        for name in result.changed { cancelled += cancel(policy: name, status: 503, code: "policy_changed") }
        audit.record(["event": event, "policies": result.loaded.count, "changed": result.changed.count,
                      "errors": result.errors.count, "failed": store.lastFailures.keys.sorted(), "cancelled": cancelled])
        return (result.loaded, result.errors, cancelled)
    }

    // MARK: Control channel (FD 3)

    /// Serves the manager's control socket until it closes.
    public func serveControl(_ fd: Int32) {
        while true {
            guard let header = receiveWithDescriptor(fd, capacity: 4), header.bytes.count == 4 else { return }
            let length = Int(header.bytes[0]) << 24 | Int(header.bytes[1]) << 16 | Int(header.bytes[2]) << 8 | Int(header.bytes[3])
            guard length <= 1 << 20, let body = length == 0 ? [] : readExactly(fd, length) else {
                header.descriptor.map { _ = close($0) }
                return
            }
            let reply = handleControl(body, descriptor: header.descriptor)
            let data = (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])) ?? Data("{}".utf8)
            let size = UInt32(data.count)
            let frame = [UInt8(size >> 24), UInt8((size >> 16) & 0xff), UInt8((size >> 8) & 0xff), UInt8(size & 0xff)] + Array(data)
            guard writeAll(fd, frame) else { return }
        }
    }

    func handleControl(_ body: [UInt8], descriptor: Int32?) -> [String: Any] {
        var passed = descriptor
        defer { if let passed { close(passed) } }
        guard let message = try? BrokerJSON.object(Data(body)) as? [String: Any],
              let op = message["op"] as? String else { return ["ok": false, "code": "bad_message"] }
        switch op {
        case "attach":
            if message["reattach"] as? Bool != true { BrokerFault.hit("broker.attach") }
            guard let channel = passed else { return ["ok": false, "code": "channel_required"] }
            let reply = attach(message, channel: channel)
            if reply["ok"] as? Bool == true { passed = nil }  // now owned by the run
            return reply
        case "detach":
            BrokerFault.hit("broker.detach")
            guard let vm = message["vm"] as? String, let run = message["run"] as? String else {
                return ["ok": false, "code": "bad_message"]
            }
            return ["ok": true, "cancelled": detach(key: "\(vm)/\(run)", reason: "detached")]
        case "policies":
            // B01A2b: the whole policy set, from the manager, which validated
            // it first; parsed again here with the same rules.
            guard let items = message["items"] as? [[String: Any]], items.count <= 64 else {
                return ["ok": false, "code": "bad_message"]
            }
            var pushed: [(name: String, data: Data)] = []
            for item in items {
                guard item.count == 2, let name = item["name"] as? String, let text = item["json"] as? String else {
                    return ["ok": false, "code": "bad_message"]
                }
                pushed.append((name, Data(text.utf8)))
            }
            guard store.directory == nil else { return ["ok": false, "code": "directory_mode"] }
            refusals.keep(only: Set(pushed.map(\.name)))  // a removed policy's refusals go with it
            let result = applyReload("policies") { $0.install(pushed) }
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": result.cancelled]
        case "reload":
            let result = applyReload("reload") { $0.reload() }
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": result.cancelled]
        case "disable", "enable":
            // Any valid name: a disable recorded by the manager holds even for
            // a policy that is not loaded right now (B01A2c).
            guard let name = message["policy"] as? String, validName(name) else { return ["ok": false, "code": "bad_message"] }
            store.setEnabled(name, op == "enable")
            let cancelled = op == "disable" ? cancel(policy: name, status: 503, code: "policy_disabled") : 0
            audit.record(["event": op, "policy": name, "cancelled": cancelled])
            return ["ok": true, "cancelled": cancelled]
        case "credential-set":
            // B01A2b: the value arrives base64 over the manager's control
            // socket and is written by this process, so the item's partition
            // list names the broker. It is never logged or echoed.
            guard let name = message["name"] as? String, validName(name, max: 128),
                  let encoded = message["value"] as? String, encoded.utf8.count <= 8192,
                  var bytes = Data(base64Encoded: encoded).map({ [UInt8]($0) }) else {
                return ["ok": false, "code": "bad_message"]
            }
            defer { wipe(&bytes) }
            guard (try? BrokerCredential(bytes)) != nil else { return ["ok": false, "code": "invalid_value"] }
            do {
                try BrokerCredential.store(name: name, value: bytes, keychain: store.keychain)
            } catch {
                return ["ok": false, "code": "keychain", "reason": "\(error)"]
            }
            audit.record(["event": "credential-set", "credential": name])
            let result = applyReload("reload") { $0.reload() }
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": result.cancelled]
        case "credential-delete", "credential-exists":
            guard let name = message["name"] as? String, validName(name, max: 128) else {
                return ["ok": false, "code": "bad_message"]
            }
            do {
                if op == "credential-exists" {
                    return ["ok": true, "exists": try BrokerCredential.exists(name: name, keychain: store.keychain)]
                }
                let deleted = try BrokerCredential.delete(name: name, keychain: store.keychain)
                audit.record(["event": "credential-delete", "credential": name, "deleted": deleted])
                return ["ok": true, "deleted": deleted]
            } catch is BrokerCredentialNotOwner {
                return ["ok": false, "code": "not_owner"]
            } catch {
                return ["ok": false, "code": "keychain", "reason": "\(error)"]
            }
        case "refusals":
            // B01F2: one policy's refusals, or every policy's (a planned restart).
            let policy = message["policy"] as? String
            guard policy.map({ validName($0) }) ?? true else { return ["ok": false, "code": "bad_message"] }
            return refusals.list(policy: policy).merging(["ok": true]) { $1 }
        case "refusals-restore":
            refusals.restore(message)
            return ["ok": true]
        case "status":
            return ["ok": true, "runs": lock.withLock { runs.values.map(status) }, "notLoaded": store.lastFailures]
        case "cancel-all":
            // L06D3c: before a planned restart (new upstream ports on Linux),
            // every in-flight request ends with 503 policy_changed, as an edit
            // ends its own policy's requests, instead of being cut.
            let cancelled = cancelAll(status: 503, code: "policy_changed")
            audit.record(["event": "cancel-all", "cancelled": cancelled])
            return ["ok": true, "cancelled": cancelled]
#if KOALA_FAULT_POINTS
        case "KOALA_FAULT_POINT":  // named so the release gate finds it
            guard let point = message["point"] as? String else { return ["ok": false, "code": "bad_message"] }
            BrokerFault.arm(point)
            return ["ok": true]
#endif
        default:
            return ["ok": false, "code": "unknown_op"]
        }
    }

    private func status(_ run: AttachedRun) -> [String: Any] {
        run.lock.withLock {
            ["vm": run.vm, "run": run.run, "connections": run.live.count,
             "grants": run.grants.values.map { ["name": $0.name, "policy": $0.policy, "active": $0.active,
                                                 "requests": $0.requests, "refused": $0.refused] }]
        }
    }

    func attach(_ message: [String: Any], channel: Int32) -> [String: Any] {
        guard let vm = message["vm"] as? String, validName(vm, max: 128),
              let run = message["run"] as? String, validName(run, max: 128),
              let list = message["grants"] as? [[String: Any]], (1...16).contains(list.count)
        else { return ["ok": false, "code": "bad_message"] }
        var grants: [String: GrantState] = [:]
        var environment: [String: [String: String]] = [:]
        var order: [String] = []
        let reattach = message["reattach"] as? Bool == true
        for item in list {
            guard let name = item["name"] as? String, validName(name), grants[name] == nil,
                  let policyName = item["policy"] as? String else { return ["ok": false, "code": "bad_grant"] }
            // A new run needs an enabled policy; a live run being re-attached
            // after a broker restart keeps its grant while the policy is disabled.
            guard let entry = reattach ? store.loaded(policyName) : store.entry(policyName) else {
                return ["ok": false, "code": "unknown_policy", "policy": policyName]
            }
            let limits: BrokerPolicy.Limits
            do { limits = try entry.policy.perVM.tightened(by: item["limits"]) } catch {
                return ["ok": false, "code": "bad_limits", "reason": "\(error)"]
            }
            grants[name] = GrantState(name: name, policy: policyName, limits: limits)
            environment[name] = entry.policy.guestEnvironment(grant: name)
            order.append(name)
        }
        // C34: a new run whose grants would set the same guest variable is
        // refused (a live run re-attached keeps what it has).
        if !reattach, let clash = BrokerPolicy.environmentConflict(order.map { ($0, Set(environment[$0]!.keys)) }) {
            return ["ok": false, "code": "environment_conflict", "policy": grants[clash.second]!.policy,
                    "reason": BrokerPolicy.conflictReason(variable: clash.variable, first: clash.first, second: clash.second)]
        }
        let key = "\(vm)/\(run)"
        let attached = AttachedRun(vm: vm, run: run, channel: channel, grants: grants)
        let replaced = lock.withLock { () -> Bool in
            if runs[key] != nil { return true }
            runs[key] = attached
            return false
        }
        guard !replaced else { return ["ok": false, "code": "already_attached"] }
        let thread = Thread { [self] in serveChannel(attached, key: key) }
        thread.name = "channel-\(vm)"
        thread.start()
        audit.record(["event": "attach", "vm": vm, "run": run, "grants": grants.count])
        return ["ok": true, "environment": environment]
    }

    /// Cancels every connection of the run, closes its channel and forgets it.
    func detach(key: String, reason: String) -> Int {
        guard let attached = lock.withLock({ runs.removeValue(forKey: key) }) else { return 0 }
        let live = attached.lock.withLock { () -> [Connection] in
            attached.detached = true
            return Array(attached.live.values)
        }
        live.forEach { $0.cancel(503, "revoked") }
        shutdown(attached.channel, Int32(SHUT_RDWR))
        let started = now()
        while now() - started < 2, attached.lock.withLock({ !attached.live.isEmpty }) { usleep(20_000) }
        audit.record(["event": "detach", "vm": attached.vm, "run": attached.run, "reason": reason, "cancelled": live.count,
                      "remaining": attached.lock.withLock { attached.live.count }, "drainMs": Int((now() - started) * 1000)])
        return live.count
    }

    func cancelAll(status: Int, code: String) -> Int {
        let all = lock.withLock { Array(runs.values) }
        var cancelled = 0
        for attached in all {
            let live = attached.lock.withLock { Array(attached.live.values) }
            live.forEach { $0.cancel(status, code) }
            cancelled += live.count
        }
        return cancelled
    }

    func cancel(policy: String, status: Int, code: String) -> Int {
        let all = lock.withLock { Array(runs.values) }
        var cancelled = 0
        for attached in all {
            let matching = attached.lock.withLock { attached.live.values.filter { $0.policy == policy } }
            matching.forEach { $0.cancel(status, code) }
            cancelled += matching.count
        }
        return cancelled
    }

    // MARK: Per-VM channel

    private func serveChannel(_ attached: AttachedRun, key: String) {
        while true {
            var entry = pollfd(fd: attached.channel, events: Int16(POLLIN), revents: 0)
            let ready = poll(&entry, 1, 500)
            if attached.lock.withLock({ attached.detached }) { break }
            if ready == 0 { continue }
            if entry.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 && entry.revents & Int16(POLLIN) == 0 { break }
            guard let message = receiveWithDescriptor(attached.channel, capacity: 256) else { break }
            guard let fd = message.descriptor else {
                audit.record(["event": "channel_message_refused", "vm": attached.vm, "run": attached.run, "reason": "no_descriptor"])
                continue
            }
            // {"grant": NAME, "id": N}. The ack tells the sender it may close
            // its copy: on macOS a passed socket whose only reference is in
            // flight can be flushed by the kernel's in-flight descriptor
            // collector, so the sender keeps it open until acknowledged.
            let object = try? BrokerJSON.object(Data(message.bytes)) as? [String: Any]
            let id = object.flatMap { jsonInteger($0["id"]) }
            if let id, id >= 0 {
                _ = sendWithDescriptor(attached.channel, Array("{\"ack\":\(id)}".utf8), descriptor: nil)
            }
            guard let object, object.count == 2, id != nil, let grant = object["grant"] as? String,
                  let state = attached.grants[grant]
            else {
                close(fd)
                audit.record(["event": "channel_message_refused", "vm": attached.vm, "run": attached.run, "reason": "unknown_grant"])
                continue
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { close(fd); continue }
            setTimeouts(fd, seconds: 10)
            let connection = Connection(fd: fd, policy: state.policy)
            let admitted = attached.lock.withLock { () -> Bool in
                guard !attached.detached, attached.live.count < attached.connectionCap else { return false }
                attached.live[ObjectIdentifier(connection)] = connection
                return true
            }
            guard admitted else {
                _ = writeAll(fd, errorResponse(429, "busy"))
                close(fd)
                record(attached, state, method: nil, rule: nil, status: 429, outcome: "busy", requestBytes: 0, responseBytes: 0,
                       upstreamMs: nil, started: now())
                continue
            }
            let thread = Thread { [self] in
                handle(connection, attached, state)
                attached.lock.withLock { _ = attached.live.removeValue(forKey: ObjectIdentifier(connection)) }
                connection.close()
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
        _ = detach(key: key, reason: "channel_closed")
        close(attached.channel)
    }

    func record(_ attached: AttachedRun, _ state: GrantState, method: String?, rule: String?, status: Int, outcome: String,
                requestBytes: Int, responseBytes: Int, upstreamMs: Int?, started: Double) {
        audit.record(["event": "request", "vm": attached.vm, "run": attached.run, "grant": state.name, "policy": state.policy,
                      "method": method.map { $0 as Any } ?? NSNull(), "rule": rule.map { $0 as Any } ?? NSNull(),
                      "status": status, "outcome": outcome, "requestBytes": requestBytes, "responseBytes": responseBytes,
                      "upstreamMs": upstreamMs.map { $0 as Any } ?? NSNull(), "totalMs": Int((now() - started) * 1000)])
    }

    // MARK: One guest connection

    private func handle(_ connection: Connection, _ attached: AttachedRun, _ state: GrantState) {
        BrokerFault.hit("broker.request")
        let started = now()
        let fd = connection.fd
        func refuse(_ refusal: Refusal, method: String? = nil, rule: String? = nil, bytes: Int = 0) {
            let response = errorResponse(refusal.status, refusal.code)
            if refusal.code != "closed" {
                _ = writeAll(fd, response)
                // C32: every request the broker refuses counts, not only
                // those over a limit (`koala policy status`).
                attached.lock.withLock { state.refused += 1 }
            }
            record(attached, state, method: method, rule: rule, status: refusal.status, outcome: refusal.code,
                   requestBytes: bytes, responseBytes: response.count, upstreamMs: nil, started: started)
        }
        guard let entry = store.entry(state.policy) else { return refuse(Refusal(503, "policy_disabled")) }
        let policy = entry.policy
        let request: GuestRequest
        do {
            request = try readGuestRequest(fd, deadline: started + 10, maxBody: policy.maxBodyBytes)
        } catch let refusal as Refusal {
            return refuse(connection.reason.map { Refusal($0.0, $0.1) } ?? refusal)
        } catch { return refuse(Refusal(400, "bad_request")) }
        let requestBytes = request.body.count
        if let reason = connection.reason { return refuse(Refusal(reason.0, reason.1), method: request.method, bytes: requestBytes) }
        let matched: MatchedRequest
        do {
            matched = try policy.match(method: request.method, target: request.target, headers: request.headers)
            try policy.checkBody(request.body, contentType: request.header("content-type"))
        } catch let refusal as Refusal {
            refusals.record(policy: state.policy, rules: policy.rules, method: request.method, target: request.target,
                            code: refusal.code,
                            field: refusal.code == "field_not_allowed" ? policy.refusedPinnedField(request.body) : nil)
            return refuse(refusal, method: request.method, bytes: requestBytes)
        } catch { return refuse(Refusal(400, "bad_request")) }
        // Rate, then concurrency, both owned by this run's grant.
        let admission = attached.lock.withLock { () -> Refusal? in
            let time = now(), rate = Double(state.limits.requestsPerMinute)
            state.bucket = min(rate, state.bucket + (time - state.bucketTime) * rate / 60)
            state.bucketTime = time
            if state.bucket < 1 { return Refusal(429, "rate_limited") }
            if state.active >= state.limits.concurrency { return Refusal(429, "busy") }
            state.bucket -= 1
            state.active += 1
            state.requests += 1
            return nil
        }
        if let admission { return refuse(admission, method: request.method, rule: matched.rule.path, bytes: requestBytes) }
        defer { attached.lock.withLock { state.active -= 1 } }

        // B01C1, C28B: a minter's token is sent, never the key it signs with.
        var credentials = entry.credentials
        for name in policy.mints.keys.sorted() {
            let minter = policy.mints[name]!
            guard let key = entry.credentials[minter.key] else {
                return refuse(Refusal(503, "credential_unavailable"), method: request.method, rule: matched.rule.path,
                              bytes: requestBytes)
            }
            do {
                let (token, minted) = try store.tokens.token(policy: state.policy, minter: name, now: now) {
                    try Minting.mint(policy: policy, minter: minter, key: key, now: now())
                }
                if minted {
                    var event: [String: Any] = ["event": "mint", "policy": state.policy, "status": minter.status, "outcome": "ok",
                                                "lifetimeSeconds": Int(token.expiresAt - token.mintedAt)]
                    if policy.mints.count > 1 { event["minter"] = name }
                    if case .githubApp(let app) = minter.kind {
                        event["repositories"] = app.repositories.map { $0.count as Any } ?? NSNull()
                    }
                    audit.record(event)
                }
                credentials[mintedKey(name)] = token.credential
            } catch {
                let failure = error as? MintFailure ?? MintFailure(status: 0, reason: "upstream_error")
                var event: [String: Any] = ["event": "mint", "policy": state.policy, "status": failure.status,
                                            "outcome": failure.reason]
                if policy.mints.count > 1 { event["minter"] = name }
                audit.record(event)
                return refuse(Refusal(502, "mint_failed"), method: request.method, rule: matched.rule.path, bytes: requestBytes)
            }
        }
        let relay = UpstreamRelay(connection: connection, policy: policy, credentials: credentials,
                                  limits: state.limits, matched: matched, request: request)
        let result = relay.run()
        // A token GitHub no longer accepts is not used again.
        if !policy.mints.isEmpty, result.status == 401 { store.tokens.discard(state.policy) }
        record(attached, state, method: request.method, rule: matched.rule.path, status: result.status, outcome: result.outcome,
               requestBytes: requestBytes, responseBytes: result.bytes, upstreamMs: result.upstreamMs, started: started)
    }
}

public func brokerLog(_ line: String) {
    FileHandle.standardError.write(Data("koala-broker: \(line)\n".utf8))
}

// MARK: - Upstream relay

/// One upstream request: on macOS through its own ephemeral URLSession, on
/// Linux through an `HTTPExchange` (L06D3b). Both feed the same handlers
/// (`onHead`, `onData`, `onComplete`), which write straight to the guest.
final class UpstreamRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result { let status: Int; let outcome: String; let bytes: Int; let upstreamMs: Int? }

    /// An upstream response's status and headers, from either transport.
    struct Head { let status: Int; let headers: [(String, String)] }

    /// Why an upstream transfer ended early, from either transport.
    enum Ending { case timedOut, cancelled, tls, failed }

    private let connection: Connection
    private let policy: BrokerPolicy
    /// C28A: the policy's keys by local name (a GitHub App's: the minted token as `main`).
    private let credentials: [String: BrokerCredential]
    private let limits: BrokerPolicy.Limits
    private let matched: MatchedRequest
    private let request: GuestRequest
    private let done = DispatchSemaphore(value: 0)
    private var guardian: EchoGuard
    private var headersSent = false
    private var eventStream = false
    private var buffered: [UInt8]?
    private var upstreamHead: Head?
    private var upstreamStatus = 0
    private var outcome = "ok"
    private var finalStatus = 0
    private var sent = 0
    private var received = 0
    private var finished = false
    private var startedAt = now()
    private var firstByteAt: Double?

    init(connection: Connection, policy: BrokerPolicy, credentials: [String: BrokerCredential], limits: BrokerPolicy.Limits,
         matched: MatchedRequest, request: GuestRequest) {
        self.connection = connection; self.policy = policy; self.credentials = credentials
        self.limits = limits; self.matched = matched; self.request = request
        guardian = EchoGuard(Array(credentials.values))
    }

    /// A v1 policy's one key, as `main`.
    convenience init(connection: Connection, policy: BrokerPolicy, credential: BrokerCredential?, limits: BrokerPolicy.Limits,
                     matched: MatchedRequest, request: GuestRequest) {
        self.init(connection: connection, policy: policy, credentials: credential.map { ["main": $0] } ?? [:],
                  limits: limits, matched: matched, request: request)
    }

    /// Whether any of the policy's keys appears in `bytes` (rule 3).
    private func reflects(_ bytes: [UInt8]) -> Bool { credentials.values.contains { $0.appears(in: bytes) } }

    /// The upstream request, before either transport sends it.
    private struct Prepared {
        let url: URL
        /// Set in order; a later value for the same name replaces an earlier one.
        let headers: [(String, String)]
        let body: [UInt8]?
    }

    private enum Preparation {
        case ready(Prepared)
        /// A key the request needs isn't loaded.
        case missingKey
        case invalid
    }

    /// C28A: the request with what the policy adds, in order: the path's key
    /// segment, query values after the VM's, headers replacing the same name.
    private func prepare() -> Preparation {
        guard var components = URLComponents(string: policy.origin.text) else { return .invalid }
        let keys = credentials.mapValues(\.raw)
        // B01B2: a path policy's key goes in the path; never the guest's placeholder.
        guard let path = matched.upstreamPath(keys: keys) else { return .missingKey }
        // C27: the rules matched the guest's path; the origin's fixed prefix goes before it.
        components.percentEncodedPath = policy.origin.path + path
        var items = matched.query.map { "\($0.0)=\($0.1)" }
        var headers = matched.headers.map { ($0.0, $0.1) }
        for addition in policy.additions {
            guard let value = addition.render(keys) else { return .missingKey }
            switch addition.place {
            case .query(let name):
                items.append("\(name)=" + String(decoding: percentEncoded(value, keeping: isAlnum), as: UTF8.self))
            case .header(let name):
                headers.removeAll { $0.0.lowercased() == name.lowercased() }
                headers.append((name, String(decoding: value, as: UTF8.self)))
            }
        }
        if !items.isEmpty { components.percentEncodedQuery = items.joined(separator: "&") }
        guard let url = components.url else { return .invalid }
        let body = !request.body.isEmpty || ["POST", "PUT", "PATCH"].contains(request.method) ? request.body : nil
        return .ready(Prepared(url: url, headers: headers, body: body))
    }

    func run() -> Result {
        let prepared: Prepared
        switch prepare() {
        case .ready(let ready): prepared = ready
        case .missingKey:
            return Result(status: 503, outcome: "credential_unavailable",
                          bytes: write(errorResponse(503, "credential_unavailable")), upstreamMs: nil)
        case .invalid:
            return Result(status: 502, outcome: "upstream_error", bytes: write(errorResponse(502, "upstream_error")), upstreamMs: nil)
        }
        #if canImport(Darwin)
        return runURLSession(prepared)
        #else
        return runExchange(prepared)
        #endif
    }

    private var result: Result {
        Result(status: finalStatus, outcome: outcome, bytes: sent,
               upstreamMs: Int(((firstByteAt ?? now()) - startedAt) * 1000))
    }

    private func revoked() -> Result {
        let reason = connection.reason ?? (503, "revoked")
        return Result(status: reason.0, outcome: reason.1, bytes: write(errorResponse(reason.0, reason.1)), upstreamMs: nil)
    }

#if canImport(Darwin)
    private func runURLSession(_ prepared: Prepared) -> Result {
        // C29: the protocol's cache policy with no cache adds no cache header
        // (the reload policies add `cache-control: no-cache`).
        var upstream = URLRequest(url: prepared.url, cachePolicy: .useProtocolCachePolicy,
                                  timeoutInterval: TimeInterval(limits.idleSeconds))
        upstream.httpMethod = request.method
        upstream.httpShouldHandleCookies = false
        for (name, value) in URLSessionHeaders.complete(prepared.headers) { upstream.setValue(value, forHTTPHeaderField: name) }
        if let body = prepared.body { upstream.httpBody = Data(body) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = TimeInterval(limits.idleSeconds)
        configuration.timeoutIntervalForResource = TimeInterval(limits.timeoutSeconds)
        configuration.httpMaximumConnectionsPerHost = 1
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: upstream)
        guard connection.attach({ task.cancel() }) else {
            session.invalidateAndCancel()
            return revoked()
        }
        startedAt = now()
        task.resume()
        // URLSession enforces the resource timeout; this is a backstop.
        if done.wait(timeout: .now() + .seconds(limits.timeoutSeconds + 5)) == .timedOut {
            task.cancel()
            _ = done.wait(timeout: .now() + .seconds(5))
        }
        session.finishTasksAndInvalidate()
        // Every delegate callback has run once the queue drains; the fields are
        // read here only after that.
        queue.waitUntilAllOperationsAreFinished()
        return result
    }
#else
    /// L06D3b: the same transfer on Linux, on this thread: the exchange holds
    /// the server's reads while the guest is slow, so a guest that stops
    /// reading blocks only its own request (until the idle limit).
    private func runExchange(_ prepared: Prepared) -> Result {
        var headers: [(String, String)] = []
        for (name, value) in prepared.headers {  // URLRequest's setValue: the last value of a name wins
            headers.removeAll { $0.0.lowercased() == name.lowercased() }
            headers.append((name, value))
        }
        let trust: HTTPClientTrust? = policy.origin.scheme == "https"
            ? policy.pinSHA256.map { .pinned(sha256: $0) } ?? .system(additionalRoots: [])
            : nil
        let exchange = HTTPExchange()
        guard connection.attach({ exchange.cancel() }) else { return revoked() }
        startedAt = now()
        let idle = Double(limits.idleSeconds), total = Double(limits.timeoutSeconds)
        defer { exchange.close() }
        do {
            try exchange.start(method: request.method, url: prepared.url, headers: headers, body: prepared.body ?? [],
                               trust: trust, allowPlainHTTP: policy.origin.scheme == "http",
                               connectTimeout: .seconds(Int64(min(limits.idleSeconds, 30))))
            while true {
                let remaining = startedAt + total - now()
                guard remaining > 0 else { onComplete(.timedOut); break }
                switch try exchange.next(timeout: min(idle, remaining)) {
                case .head(let status, let fields):
                    if !onHead(Head(status: status, headers: fields)) { return result }
                case .body(let bytes):
                    if !onData(bytes) { return result }
                case .end:
                    onComplete(nil)
                    return result
                }
            }
        } catch let failure as HTTPExchange.Failure {
            switch failure {
            case .timeout: onComplete(.timedOut)
            case .cancelled: onComplete(.cancelled)
            case .tls: onComplete(.tls)
            case .connect, .truncated, .malformed, .refusedURL: onComplete(.failed)
            }
        } catch {
            onComplete(.failed)
        }
        return result
    }
#endif

    private func write(_ bytes: [UInt8]) -> Int {
        guard !bytes.isEmpty else { return 0 }
        if writeAll(connection.fd, bytes) { sent += bytes.count; return bytes.count }
        return 0
    }

    private func fail(_ status: Int, _ code: String) {
        outcome = code
        if !headersSent {
            finalStatus = status
            _ = write(errorResponse(status, code))
        } else if eventStream {
            // The leading blank line ends any event cut short (the echo guard
            // never releases held-back bytes), so the error is its own event.
            _ = write(chunk(Array("\n\nevent: error\ndata: {\"error\":{\"code\":\"\(code)\",\"source\":\"koala-broker\"}}\n\n".utf8)))
            _ = write(lastChunk)
        } else {
            connection.cutOff()  // cut mid-body: the guest sees a truncated response
        }
    }

    /// Non-streaming responses up to this size are scanned whole before any
    /// byte is sent, so an echo becomes a clean 502. Larger ones stream
    /// through the echo guard.
    static let bufferLimit = 1024 * 1024

    // MARK: Handlers (both transports)

    /// The response's head. False: stop the transfer.
    private func onHead(_ head: Head) -> Bool {
        firstByteAt = now()
        upstreamStatus = head.status
        upstreamHead = head
        if (300...399).contains(head.status) { fail(502, "upstream_redirect"); return false }
        let contentType = (head.headers.first { $0.0.lowercased() == "content-type" }?.1 ?? "").lowercased()
        eventStream = contentType.hasPrefix("text/event-stream")
        if eventStream && head.status < 400 { startStreaming(head) } else { buffered = [] }
        return true
    }

    /// The status line and allowlisted upstream headers, with the given framing.
    private func head(_ head: Head, framing: String) -> [UInt8] {
        var text = "HTTP/1.1 \(head.status) \(reasons[head.status] ?? "Upstream")\r\n"
        for (key, value) in head.headers {
            let name = key.lowercased()
            guard policy.responseHeaders.contains(name),
                  value.utf8.allSatisfy({ (0x20...0x7e).contains($0) || $0 == 0x09 }) else { continue }
            text += "\(name): \(value)\r\n"
        }
        return Array((text + framing + "Connection: close\r\n\r\n").utf8)
    }

    /// Sends a chunked head; false if an allowlisted header echoes the credential.
    @discardableResult
    private func startStreaming(_ upstream: Head) -> Bool {
        let bytes = head(upstream, framing: "Transfer-Encoding: chunked\r\n")
        if reflects(bytes) { fail(502, "credential_reflected"); return false }
        finalStatus = upstream.status
        headersSent = true
        _ = write(bytes)
        return true
    }

    /// False: stop the transfer.
    private func stream(_ bytes: [UInt8]) -> Bool {
        guard let ready = guardian.feed(bytes) else { fail(502, "credential_reflected"); return false }
        if !ready.isEmpty, write(chunk(ready)) == 0 { outcome = "guest_closed"; return false }
        return true
    }

    /// A piece of the body. False: stop the transfer.
    private func onData(_ data: [UInt8]) -> Bool {
        guard outcome == "ok" else { return false }
        received += data.count
        if received > limits.responseMiB * 1024 * 1024 { fail(502, "response_too_large"); return false }
        if buffered != nil {
            buffered! += data
            guard buffered!.count > Self.bufferLimit else { return true }
            // Too large to hold: errors are refused, success switches to streaming.
            guard upstreamStatus < 400, let upstream = upstreamHead, startStreaming(upstream) else {
                if outcome == "ok" { fail(502, "response_too_large") }
                return false
            }
            let held = buffered!
            buffered = nil
            return stream(held)
        }
        guard headersSent else { return true }
        return stream(data)
    }

    /// The end of the transfer: `ending` nil when the response ended normally.
    private func onComplete(_ ending: Ending?) {
        if let reason = connection.reason, outcome == "ok" { fail(reason.0, reason.1); return }
        guard outcome == "ok" else { return }
        switch ending {
        case .timedOut?:
            fail(504, now() - startedAt >= Double(limits.timeoutSeconds) - 0.5 ? "upstream_timeout" : "upstream_idle")
            return
        case .cancelled?: fail(503, "revoked"); return
        case .tls?: fail(502, "upstream_tls"); return
        case .failed?: fail(502, "upstream_error"); return
        case nil: break
        }
        if let body = buffered, let upstream = upstreamHead {
            let bytes = head(upstream, framing: "Content-Length: \(body.count)\r\n")
            if reflects(bytes) || reflects(body) {
                fail(502, "credential_reflected"); return
            }
            finalStatus = upstreamStatus
            headersSent = true
            if upstreamStatus >= 400 { outcome = "upstream_\(upstreamStatus)" }
            _ = write(bytes + body)
            return
        }
        guard headersSent else { if finalStatus == 0 { fail(502, "upstream_error") }; return }
        if let tail = guardian.finish(), !tail.isEmpty { _ = write(chunk(tail)) }
        _ = write(lastChunk)
    }

    // MARK: URLSession delegate (macOS)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)  // never followed; the 3xx is reported below
    }

#if canImport(Security)
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.cancelAuthenticationChallenge, nil)  // no client certificates or HTTP auth
        }
        guard let pin = policy.pinSHA256 else { return completionHandler(.performDefaultHandling, nil) }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        let digest = Array(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        completionHandler(digest == pin ? .useCredential : .cancelAuthenticationChallenge,
                          digest == pin ? URLCredential(trust: trust) : nil)
    }
#endif

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            firstByteAt = now()
            fail(502, "upstream_error"); return completionHandler(.cancel)
        }
        let fields = http.allHeaderFields.compactMap { key, value -> (String, String)? in
            guard let key = key as? String, let value = value as? String else { return nil }
            return (key, value)
        }
        completionHandler(onHead(Head(status: http.statusCode, headers: fields)) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !onData([UInt8](data)) { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { finished = true; done.signal() }
        guard let error else { onComplete(nil); return }
        guard let urlError = error as? URLError else { onComplete(.failed); return }
        switch urlError.code {
        case .timedOut: onComplete(.timedOut)
        case .cancelled: onComplete(.cancelled)
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed, .clientCertificateRejected:
            onComplete(.tls)
        default: onComplete(.failed)
        }
    }
}

/// S04A2B3b: crash points, in test builds only. The broker reads no files (its
/// sandbox allows the network only), so its supervisor delivers an armed
/// point over the control channel; the broker then exits at it.
enum BrokerFault {
#if KOALA_FAULT_POINTS
    private static let lock = NSLock()
    nonisolated(unsafe) private static var armed: String?

    static func arm(_ point: String) { lock.withLock { armed = point } }

    static func hit(_ point: String) {
        guard lock.withLock({ armed }) == point else { return }
        FileHandle.standardError.write(Data("koala-broker: fault point \(point)\n".utf8))
        LibC.exit(86)
    }
#else
    @inline(__always) static func hit(_ point: String) {}
#endif
}
