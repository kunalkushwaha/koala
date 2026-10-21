import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KoalaSystem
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
        let credential: BrokerCredential?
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

    init(directory: String?, keychain: String?) {
        self.directory = directory
        self.keychain = keychain
    }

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
        func add(_ name: String, _ load: () throws -> BrokerPolicy) {
            do {
                let policy = try load()
                let credential = try policy.credentialName.map { try BrokerCredential.load(name: $0, keychain: keychain) }
                next[name] = Entry(policy: policy, credential: credential)
            } catch {
                errors.append("\(name): \(error)")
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
                return new.policy != old.policy || new.credential?.raw != old.credential?.raw
            }
            entries = next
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
    private var task: URLSessionTask?
    private(set) var cancelReason: (Int, String)?

    init(fd: Int32, policy: String) { self.fd = fd; self.policy = policy }

    func attach(_ task: URLSessionTask) -> Bool {
        lock.withLock {
            if cancelReason != nil { return false }
            self.task = task
            return true
        }
    }

    var reason: (Int, String)? { lock.withLock { cancelReason } }

    private var closed = false

    /// Cancels the upstream task, or unblocks a guest read in progress. The
    /// shutdown happens under the lock, so it can never reach a descriptor
    /// number that `close()` has already released for reuse.
    func cancel(_ status: Int, _ code: String) {
        let pending = lock.withLock { () -> URLSessionTask? in
            if cancelReason == nil { cancelReason = (status, code) }
            if task == nil && !closed { shutdown(fd, Int32(SHUT_RD)) }
            return task
        }
        pending?.cancel()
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
    private let lock = NSLock()
    private var runs: [String: AttachedRun] = [:]   // "vm/run"

    /// `policies` nil: the manager pushes them (`op: policies`). `audit` is
    /// a path (host tests) or an inherited descriptor (the sandboxed broker).
    public init(policies: String?, audit: BrokerAudit, keychain: String?) throws {
        store = PolicyStore(directory: policies, keychain: keychain)
        self.audit = audit
        let result = store.reload()
        for error in result.errors { brokerLog("policy not loaded: \(error)") }
        brokerLog("ready policies=\(result.loaded.count)")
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
        guard let message = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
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
            let result = store.install(pushed)
            var cancelled = 0
            for name in result.changed { cancelled += cancel(policy: name, status: 503, code: "policy_changed") }
            audit.record(["event": "policies", "policies": result.loaded.count, "changed": result.changed.count,
                          "errors": result.errors.count, "cancelled": cancelled])
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": cancelled]
        case "reload":
            let result = store.reload()
            var cancelled = 0
            for name in result.changed { cancelled += cancel(policy: name, status: 503, code: "policy_changed") }
            audit.record(["event": "reload", "policies": result.loaded.count, "changed": result.changed.count,
                          "errors": result.errors.count, "cancelled": cancelled])
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": cancelled]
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
            let result = store.reload()
            var cancelled = 0
            for changed in result.changed { cancelled += cancel(policy: changed, status: 503, code: "policy_changed") }
            return ["ok": true, "policies": result.loaded, "errors": result.errors, "cancelled": cancelled]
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
            } catch {
                return ["ok": false, "code": "keychain", "reason": "\(error)"]
            }
        case "status":
            return ["ok": true, "runs": lock.withLock { runs.values.map(status) }]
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
        for item in list {
            guard let name = item["name"] as? String, validName(name), grants[name] == nil,
                  let policyName = item["policy"] as? String else { return ["ok": false, "code": "bad_grant"] }
            // A new run needs an enabled policy; a live run being re-attached
            // after a broker restart keeps its grant while the policy is disabled.
            let reattach = message["reattach"] as? Bool == true
            guard let entry = reattach ? store.loaded(policyName) : store.entry(policyName) else {
                return ["ok": false, "code": "unknown_policy", "policy": policyName]
            }
            let limits: BrokerPolicy.Limits
            do { limits = try entry.policy.perVM.tightened(by: item["limits"]) } catch {
                return ["ok": false, "code": "bad_limits", "reason": "\(error)"]
            }
            grants[name] = GrantState(name: name, policy: policyName, limits: limits)
            environment[name] = entry.policy.guestEnvironment.mapValues { $0.replacingOccurrences(of: "{grant}", with: name) }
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
            let object = try? JSONSerialization.jsonObject(with: Data(message.bytes)) as? [String: Any]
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
            if refusal.code != "closed" { _ = writeAll(fd, response) }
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
            return refuse(refusal, method: request.method, bytes: requestBytes)
        } catch { return refuse(Refusal(400, "bad_request")) }
        // Rate, then concurrency, both owned by this run's grant.
        let admission = attached.lock.withLock { () -> Refusal? in
            let time = now(), rate = Double(state.limits.requestsPerMinute)
            state.bucket = min(rate, state.bucket + (time - state.bucketTime) * rate / 60)
            state.bucketTime = time
            if state.bucket < 1 { state.refused += 1; return Refusal(429, "rate_limited") }
            if state.active >= state.limits.concurrency { state.refused += 1; return Refusal(429, "busy") }
            state.bucket -= 1
            state.active += 1
            state.requests += 1
            return nil
        }
        if let admission { return refuse(admission, method: request.method, rule: matched.rule.path, bytes: requestBytes) }
        defer { attached.lock.withLock { state.active -= 1 } }

        // B01C1: a GitHub App policy sends a minted installation token, never its key.
        var credential = entry.credential
        if case .githubApp(let app) = policy.scheme {
            guard let key = entry.credential else {
                return refuse(Refusal(503, "credential_unavailable"), method: request.method, rule: matched.rule.path,
                              bytes: requestBytes)
            }
            do {
                let (token, minted) = try store.tokens.token(policy: state.policy, now: now) {
                    try GitHubAppMinter.mint(policy: policy, app: app, key: key, now: now())
                }
                if minted {
                    audit.record(["event": "mint", "policy": state.policy, "status": 201, "outcome": "ok",
                                  "lifetimeSeconds": Int(token.expiresAt - token.mintedAt),
                                  "repositories": app.repositories.map { $0.count as Any } ?? NSNull()])
                }
                credential = token.credential
            } catch {
                let failure = error as? MintFailure ?? MintFailure(status: 0, reason: "upstream_error")
                audit.record(["event": "mint", "policy": state.policy, "status": failure.status, "outcome": failure.reason])
                return refuse(Refusal(502, "mint_failed"), method: request.method, rule: matched.rule.path, bytes: requestBytes)
            }
        }
        let relay = UpstreamRelay(connection: connection, policy: policy, credential: credential,
                                  limits: state.limits, matched: matched, request: request)
        let result = relay.run()
        // A token GitHub no longer accepts is not used again.
        if case .githubApp = policy.scheme, result.status == 401 { store.tokens.discard(state.policy) }
        record(attached, state, method: request.method, rule: matched.rule.path, status: result.status, outcome: result.outcome,
               requestBytes: requestBytes, responseBytes: result.bytes, upstreamMs: result.upstreamMs, started: started)
    }
}

public func brokerLog(_ line: String) {
    FileHandle.standardError.write(Data("koala-broker: \(line)\n".utf8))
}

// MARK: - Upstream relay

/// One upstream request through its own ephemeral URLSession. Delegate
/// callbacks run on a private serial queue and write straight to the guest.
final class UpstreamRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result { let status: Int; let outcome: String; let bytes: Int; let upstreamMs: Int? }

    private let connection: Connection
    private let policy: BrokerPolicy
    private let credential: BrokerCredential?
    private let limits: BrokerPolicy.Limits
    private let matched: MatchedRequest
    private let request: GuestRequest
    private let done = DispatchSemaphore(value: 0)
    private var guardian: EchoGuard
    private var headersSent = false
    private var eventStream = false
    private var buffered: [UInt8]?
    private var upstreamResponse: HTTPURLResponse?
    private var upstreamStatus = 0
    private var outcome = "ok"
    private var finalStatus = 0
    private var sent = 0
    private var received = 0
    private var finished = false
    private var startedAt = now()
    private var firstByteAt: Double?

    init(connection: Connection, policy: BrokerPolicy, credential: BrokerCredential?, limits: BrokerPolicy.Limits,
         matched: MatchedRequest, request: GuestRequest) {
        self.connection = connection; self.policy = policy; self.credential = credential
        self.limits = limits; self.matched = matched; self.request = request
        guardian = EchoGuard(credential)
    }

    func run() -> Result {
        #if !canImport(Darwin)
        // L01B3: Linux URLSession cannot pin an upstream (no server-trust
        // challenge), so no upstream request is made until the AsyncHTTPClient
        // transport (L06). Unpinned upstreams are refused too: one rule.
        return Result(status: 501, outcome: "unsupported_host",
                      bytes: write(errorResponse(501, "unsupported_host")), upstreamMs: nil)
        #else
        guard var components = URLComponents(string: policy.origin.text) else {
            return Result(status: 502, outcome: "upstream_error", bytes: write(errorResponse(502, "upstream_error")), upstreamMs: nil)
        }
        // B01B2: a path policy's key goes in the path; never the guest's placeholder.
        guard let path = matched.upstreamPath(key: credential?.raw) else {
            return Result(status: 503, outcome: "credential_unavailable",
                          bytes: write(errorResponse(503, "credential_unavailable")), upstreamMs: nil)
        }
        components.percentEncodedPath = path
        var items = matched.query.map { "\($0.0)=\($0.1)" }
        if case .query(let name) = policy.scheme, let credential {
            items.append("\(name)=" + String(decoding: percentEncoded(credential.raw, keeping: isAlnum), as: UTF8.self))
        }
        if !items.isEmpty { components.percentEncodedQuery = items.joined(separator: "&") }
        guard let url = components.url else {
            return Result(status: 502, outcome: "upstream_error", bytes: write(errorResponse(502, "upstream_error")), upstreamMs: nil)
        }
        var upstream = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                  timeoutInterval: TimeInterval(limits.idleSeconds))
        upstream.httpMethod = request.method
        upstream.httpShouldHandleCookies = false
        for (name, value) in matched.headers { upstream.setValue(value, forHTTPHeaderField: name) }
        if let credential {
            let secret = String(decoding: credential.raw, as: UTF8.self)
            switch policy.scheme {
            case .bearer: upstream.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            case .header(let name): upstream.setValue(secret, forHTTPHeaderField: name)
            case .basic: upstream.setValue("Basic " + Data(credential.raw).base64EncodedString(), forHTTPHeaderField: "Authorization")
            case .authorization(let type): upstream.setValue(type + " " + secret, forHTTPHeaderField: "Authorization")
            case .githubApp: upstream.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            case .none, .query, .path: break
            }
        }
        if !request.body.isEmpty || ["POST", "PUT", "PATCH"].contains(request.method) { upstream.httpBody = Data(request.body) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = TimeInterval(limits.idleSeconds)
        configuration.timeoutIntervalForResource = TimeInterval(limits.timeoutSeconds)
        configuration.httpMaximumConnectionsPerHost = 1
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: upstream)
        guard connection.attach(task) else {
            session.invalidateAndCancel()
            let reason = connection.reason ?? (503, "revoked")
            return Result(status: reason.0, outcome: reason.1, bytes: write(errorResponse(reason.0, reason.1)), upstreamMs: nil)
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
        return Result(status: finalStatus, outcome: outcome, bytes: sent,
                      upstreamMs: Int(((firstByteAt ?? now()) - startedAt) * 1000))
        #endif
    }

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

    // MARK: URLSession delegate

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

    /// Non-streaming responses up to this size are scanned whole before any
    /// byte is sent, so an echo becomes a clean 502. Larger ones stream
    /// through the echo guard.
    static let bufferLimit = 1024 * 1024

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        firstByteAt = now()
        guard let http = response as? HTTPURLResponse else { fail(502, "upstream_error"); return completionHandler(.cancel) }
        upstreamStatus = http.statusCode
        upstreamResponse = http
        if (300...399).contains(http.statusCode) { fail(502, "upstream_redirect"); return completionHandler(.cancel) }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        eventStream = contentType.hasPrefix("text/event-stream")
        if eventStream && http.statusCode < 400 { startStreaming(http) } else { buffered = [] }
        completionHandler(.allow)
    }

    /// The status line and allowlisted upstream headers, with the given framing.
    private func head(_ http: HTTPURLResponse, framing: String) -> [UInt8] {
        var text = "HTTP/1.1 \(http.statusCode) \(reasons[http.statusCode] ?? "Upstream")\r\n"
        for (key, value) in http.allHeaderFields {
            guard let name = (key as? String)?.lowercased(), policy.responseHeaders.contains(name),
                  let value = value as? String, value.utf8.allSatisfy({ (0x20...0x7e).contains($0) || $0 == 0x09 })
            else { continue }
            text += "\(name): \(value)\r\n"
        }
        return Array((text + framing + "Connection: close\r\n\r\n").utf8)
    }

    /// Sends a chunked head; false if an allowlisted header echoes the credential.
    @discardableResult
    private func startStreaming(_ http: HTTPURLResponse) -> Bool {
        let bytes = head(http, framing: "Transfer-Encoding: chunked\r\n")
        if let credential, credential.appears(in: bytes) { fail(502, "credential_reflected"); return false }
        finalStatus = http.statusCode
        headersSent = true
        _ = write(bytes)
        return true
    }

    private func stream(_ bytes: [UInt8], _ task: URLSessionTask) {
        guard let ready = guardian.feed(bytes) else { fail(502, "credential_reflected"); task.cancel(); return }
        if !ready.isEmpty, write(chunk(ready)) == 0 { outcome = "guest_closed"; task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard outcome == "ok" else { return }
        received += data.count
        if received > limits.responseMiB * 1024 * 1024 { fail(502, "response_too_large"); dataTask.cancel(); return }
        if buffered != nil {
            buffered! += data
            guard buffered!.count > Self.bufferLimit else { return }
            // Too large to hold: errors are refused, success switches to streaming.
            guard upstreamStatus < 400, let http = upstreamResponse, startStreaming(http) else {
                if outcome == "ok" { fail(502, "response_too_large") }
                dataTask.cancel(); return
            }
            let held = buffered!
            buffered = nil
            stream(held, dataTask)
            return
        }
        guard headersSent else { return }
        stream([UInt8](data), dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { finished = true; done.signal() }
        if let reason = connection.reason, outcome == "ok" { fail(reason.0, reason.1); return }
        guard outcome == "ok" else { return }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut:
                fail(504, now() - startedAt >= Double(limits.timeoutSeconds) - 0.5 ? "upstream_timeout" : "upstream_idle")
            case .cancelled: fail(503, "revoked")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .secureConnectionFailed, .clientCertificateRejected:
                fail(502, "upstream_tls")
            default: fail(502, "upstream_error")
            }
            return
        }
        if error != nil { fail(502, "upstream_error"); return }
        if let body = buffered, let http = upstreamResponse {
            let bytes = head(http, framing: "Content-Length: \(body.count)\r\n")
            if let credential, credential.appears(in: bytes) || credential.appears(in: body) {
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
