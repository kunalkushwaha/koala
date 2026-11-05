// L04B4: the real koala-broker, started by the supervisor. Confined, it
// answers the first exchange and the supervisor's check accepts it; started
// unconfined, it refuses before serving its control socket and says why.
// L04B4_LEARN_SYSCALLS=1 runs the confined case with every syscall allowed
// (scripts/learn-broker-syscalls.sh).
#if os(Linux)
import Foundation
import KoalaBroker
import KoalaSystem
import KoalaTestSupport
import Testing
@_spi(Testing) @testable import KoalaNetwork

private func products(_ name: String) throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private struct BrokerRig {
    let root: URL
    let configuration: BrokerHostConfiguration
    /// L06D3a: the broker's credential store, as the manager configures it:
    /// a root and a key directory of their own.
    var credentialRoot: String { root.appendingPathComponent("data/broker-secrets").path }
    var credentialKey: String { root.appendingPathComponent("config/broker/secret.key").path }
    init(credentials: Bool = true) throws {
        root = URL(fileURLWithPath: "/tmp/kbc-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("policies"),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        configuration = BrokerHostConfiguration(
            helper: try products("koala-broker"), policies: root.appendingPathComponent("policies").path,
            audit: root.appendingPathComponent("audit/audit.jsonl").path,
            diagnostics: root.appendingPathComponent("broker.log").path,
            credentialRoot: credentials ? root.appendingPathComponent("data/broker-secrets").path : nil,
            credentialKey: credentials ? root.appendingPathComponent("config/broker/secret.key").path : nil)
    }
    var diagnostics: String {
        (try? String(contentsOfFile: configuration.diagnostics, encoding: .utf8)) ?? ""
    }
}

@Suite(.serialized)
struct BrokerConfinementTests {
    @Test func theRealBrokerRunsConfinedAndTheSupervisorAcceptsIt() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let learning = ProcessInfo.processInfo.environment["L04B4_LEARN_SYSCALLS"] == "1"
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: true, spawnSyscalls: learning ? allSyscallNames() : nil)
        // Attaching starts the broker (the first exchange, then the check);
        // the attach itself, with no grants, is the broker's to refuse.
        _ = try? await supervisor.attach(vmID: "vm-l04b4", runID: "run-1", grants: [])
        let running = await supervisor.running, pid = await supervisor.pidForTesting
        #expect(running, "the broker did not start: \(rig.diagnostics)")
        #expect(isConfinedChild(pid: pid))
        #expect(!rig.diagnostics.contains("refused"), "\(rig.diagnostics)")

        // L06D3a: the confined broker keeps its own credentials (this run also
        // teaches the profile the store's syscalls).
        let value = "l06d3a-credential-0123456789"
        let set = try await send(supervisor, ["op": "credential-set", "name": "github",
                                                    "value": Data(value.utf8).base64EncodedString()])
        #expect(set["ok"] as? Bool == true, "\(set) \(rig.diagnostics)")
        let exists = try await send(supervisor, ["op": "credential-exists", "name": "github"])
        #expect(exists["exists"] as? Bool == true, "\(exists)")
        let item = rig.credentialRoot + "/broker-credential.v1/github"
        let onDisk = try Data(contentsOf: URL(fileURLWithPath: item))
        #expect(onDisk.range(of: Data(value.utf8)) == nil && onDisk.range(of: Data(value.utf8).base64EncodedData()) == nil)
        #expect(FileManager.default.fileExists(atPath: rig.credentialKey))
        await supervisor.stop()

        // A new broker (a restart) reads what the last one stored, then deletes it.
        // L06D3b: a policy for a pinned HTTPS upstream, so the restarted broker
        // gets that port; a guest request through a real attached run is
        // relayed with the stored credential (this run also teaches the
        // profile the relay's syscalls).
        let upstream = try TestHTTPServer()
        defer { upstream.close() }
        upstream.serve { _ in .data(200, ["Content-Type": "application/json"], Data("{\"data\":[]}".utf8)) }
        try writePolicy(rig, "api", origin: "https://localhost:\(upstream.port)",
                        credential: "github", pin: upstream.leafSHA256)
        let restarted = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                         confineSpawn: true, spawnSyscalls: learning ? allSyscallNames() : nil)
        let attachment = try await restarted.attach(vmID: "vm-l04b4", runID: "run-2", grants: [
            NetworkBrokerGrant(name: "api", dnsName: "api.koala.internal", guestAddress: "10.0.2.3", policy: "api", limits: [:]),
        ])
        #expect(await restarted.allowedPortsForTesting == [UInt16(upstream.port)])
        let response = try guestRequest(through: attachment.helperEnd, grant: "api",
                                        "GET /v1/models HTTP/1.1\r\nHost: api.koala.internal\r\naccept: application/json\r\n\r\n")
        #expect(response.hasPrefix("HTTP/1.1 200 ") && response.hasSuffix("{\"data\":[]}"), "\(response) \(rig.diagnostics)")
        #expect(upstream.requests.first?.authorization == "Bearer " + value)
        #expect(!response.contains(value))
        close(attachment.helperEnd)
        let again = try await send(restarted, ["op": "credential-exists", "name": "github"])
        #expect(again["exists"] as? Bool == true, "\(again) \(rig.diagnostics)")
        let deleted = try await send(restarted, ["op": "credential-delete", "name": "github"])
        #expect(deleted["deleted"] as? Bool == true, "\(deleted)")
        let gone = try await send(restarted, ["op": "credential-exists", "name": "github"])
        #expect(gone["exists"] as? Bool == false, "\(gone)")
        await restarted.stop()
    }

    /// C27: a model server on this computer: plain HTTP, no key, and a POST
    /// with a body. Plain HTTP writes the head and body with writev, which TLS
    /// never does, so the HTTPS run above never taught the profile it.
    @Test func theConfinedBrokerPostsToAServerOnThisComputer() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let upstream = try TestHTTPServer(plain: true)
        defer { upstream.close() }
        upstream.serve { request in .data(200, ["Content-Type": "application/json"], request.body) }
        try writePolicy(rig, "local", origin: "http://127.0.0.1:\(upstream.port)/api", credential: nil,
                        rules: [["method": "POST", "path": "/v1/chat/completions"]])
        let learning = ProcessInfo.processInfo.environment["L04B4_LEARN_SYSCALLS"] == "1"
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: true, spawnSyscalls: learning ? allSyscallNames() : nil)
        let attachment = try await supervisor.attach(vmID: "vm-c27", runID: "run-1", grants: [
            NetworkBrokerGrant(name: "local", dnsName: "local.koala.internal", guestAddress: "10.0.2.3", policy: "local",
                               limits: [:]),
        ])
        let body = "{\"model\":\"m\",\"messages\":[]}"
        let response = try guestRequest(through: attachment.helperEnd, grant: "local",
                                        "POST /v1/chat/completions HTTP/1.1\r\nHost: local.koala.internal\r\n"
                                        + "content-type: application/json\r\ncontent-length: \(body.utf8.count)\r\n\r\n" + body)
        #expect(response.hasPrefix("HTTP/1.1 200 ") && response.hasSuffix(body), "\(response) \(rig.diagnostics)")
        #expect(upstream.requests.map(\.path) == ["/api/v1/chat/completions"])
        #expect(upstream.requests.first?.body == Data(body.utf8))
        close(attachment.helperEnd)
        await supervisor.stop()
    }

    /// L06D3a: without brokerCredentials, credential calls refuse and say why.
    @Test func withoutACredentialStoreCredentialCallsRefuse() async throws {
        let rig = try BrokerRig(credentials: false)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: true)
        _ = try? await supervisor.attach(vmID: "vm-l06d3a", runID: "run-1", grants: [])
        let set = try await send(supervisor, ["op": "credential-set", "name": "github",
                                                    "value": Data("l06d3a-credential-0123".utf8).base64EncodedString()])
        #expect(set["ok"] as? Bool == false)
        #expect((set["reason"] as? String ?? "").contains("no credential store on this host"), "\(set)")
        await supervisor.stop()
    }

    /// L06D3a: the broker's profile reaches its own store and not the
    /// manager's. A probe (cat) runs under exactly that profile's paths.
    @Test func theBrokerProfileGrantsItsStoreAndNotTheManagers() throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let mine = rig.credentialRoot + "/broker-credential.v1/item"
        let managers = rig.root.appendingPathComponent("data/secrets/guest-secret.v1/token").path
        let managerKey = rig.root.appendingPathComponent("config/secret.key").path
        for file in [mine, managers, managerKey] {
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try Data("l06d3a-\((file as NSString).lastPathComponent)".utf8).write(to: URL(fileURLWithPath: file))
        }
        try FileManager.default.createDirectory(atPath: (rig.credentialKey as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let profile = BrokerProfile.profile(
            helper: "/usr/bin/cat",
            credentials: (root: rig.credentialRoot, keyDirectory: (rig.credentialKey as NSString).deletingLastPathComponent),
            syscalls: allSyscallNames())
        #expect(confinedCat(mine, profile) == 0)
        #expect(confinedCat(managers, profile) != 0)
        #expect(confinedCat(managerKey, profile) != 0)
    }

    // MARK: L06D3c: TCP ports from the policies

    @Test func upstreamPortsComeFromThePolicies() throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(BrokerSupervisor.upstreamPorts(directory: rig.configuration.policies) == [])
        try writePolicy(rig, "openai", origin: "https://api.openai.com")
        try writePolicy(rig, "internal", origin: "https://api.internal.example:8443")
        try writePolicy(rig, "ollama", origin: "http://127.0.0.1:11434", credential: nil)
        try Data("{not a policy".utf8).write(to: URL(fileURLWithPath: rig.configuration.policies + "/broken.json"))
        #expect(BrokerSupervisor.upstreamPorts(directory: rig.configuration.policies) == [443, 8443, 11434])
    }

    /// The profile's TCP rule: a port the policies name connects, any other
    /// is refused by the sandbox (bash's /dev/tcp as the probe).
    @Test func theBrokerProfileAllowsOnlyThePolicyPorts() throws {
        let allowed = try Listener(), other = try Listener()
        defer { allowed.close(); other.close() }
        let profile = BrokerProfile.profile(helper: "/usr/bin/bash", tcpPorts: [allowed.port], syscalls: allSyscallNames())
        let probe = { (port: UInt16) in
            confinedRun("/usr/bin/bash", ["-c", "exec 3<>/dev/tcp/127.0.0.1/\(port)"], profile)
        }
        #expect(probe(allowed.port) == 0)
        #expect(probe(other.port) != 0)
        // Unconfined, both connect: the refusal is the sandbox's.
        #expect(confinedRun("/usr/bin/bash", ["-c", "exec 3<>/dev/tcp/127.0.0.1/\(other.port)"], nil) == 0)
        // No policies: no TCP at all.
        let none = BrokerProfile.profile(helper: "/usr/bin/bash", tcpPorts: [], syscalls: allSyscallNames())
        #expect(confinedRun("/usr/bin/bash", ["-c", "exec 3<>/dev/tcp/127.0.0.1/\(allowed.port)"], none) != 0)
    }

    /// L10A: neither the broker's profile nor koala-net's lets the program
    /// connect a Unix socket (Landlock does not mediate that connect), and a
    /// stream socketpair (koala-net's broker channel) still works.
    @Test func theBrokerAndNetworkProfilesConnectNoUnixSocket() throws {
        let directory = "/tmp/kbu-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = directory + "/manager.sock"
        let server = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(server) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in socketPath.utf8.enumerated() { buffer[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0 && listen(server, 4) == 0)
        let probe = try products("KoalaConfinementProbe")
        var network = NetworkHelperProfile.profile(helper: probe, syscalls: allSyscallNames())
        network.procfsRead = true  // the probe is a Swift program; koala-net (Go) needs no /proc
        for profile in [BrokerProfile.profile(helper: probe, syscalls: allSyscallNames()), network] {
            #expect(confinedOutput(probe, ["connect-unix", socketPath], profile) == "errno \(EACCES)\n")
            #expect(confinedOutput(probe, ["socketpair", "stream"], profile) == "ok\n")
            #expect(confinedOutput(probe, ["socketpair", "dgram"], profile) == "errno \(EACCES)\n")
        }
        // Unconfined, the probe connects: the refusal is the profile's.
        #expect(confinedOutput(probe, ["connect-unix", socketPath], nil) == "connected\n")
    }

    /// A policy with a new port restarts the broker with the wider list
    /// (after cancelling its in-flight requests); fewer ports do not.
    @Test func aPolicyWithANewPortRestartsTheBroker() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try writePolicy(rig, "openai", origin: "https://api.openai.com", credential: nil)
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: true)
        _ = try? await supervisor.attach(vmID: "vm-l06d3c", runID: "run-1", grants: [])
        let first = await supervisor.pidForTesting
        #expect(first > 0)
        #expect(await supervisor.allowedPortsForTesting == [443])
        let cancelled = try await send(supervisor, ["op": "cancel-all"])
        #expect(cancelled["ok"] as? Bool == true && cancelled["cancelled"] as? Int == 0, "\(cancelled)")

        try writePolicy(rig, "ollama", origin: "http://127.0.0.1:11434", credential: nil)
        let errors = try await supervisor.pushPolicies()
        #expect(errors.isEmpty, "\(errors)")
        let second = await supervisor.pidForTesting
        #expect(second > 0 && second != first, "restarted")
        #expect(await supervisor.allowedPortsForTesting == [443, 11434])
        #expect(isConfinedChild(pid: second))

        try FileManager.default.removeItem(atPath: rig.configuration.policies + "/ollama.json")
        _ = try await supervisor.pushPolicies()
        #expect(await supervisor.pidForTesting == second, "fewer ports: no restart")
        await supervisor.stop()
    }

    /// L06G2: with an HTTPS proxy, its port joins the broker's TCP rule, and
    /// the broker inherits only the proxy variables.
    @Test func aProxysPortJoinsTheBrokersRule() throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try writePolicy(rig, "openai", origin: "https://api.openai.com", credential: nil)
        let environment = ["HTTPS_PROXY": "http://proxy.corp:3128", "NO_PROXY": "internal", "AWS_SECRET": "x"]
        #expect(BrokerSupervisor.neededPorts(directory: rig.configuration.policies, environment: environment) == [443, 3128])
        #expect(BrokerSupervisor.neededPorts(directory: rig.configuration.policies, environment: [:]) == [443])
        #expect(BrokerSupervisor.proxyEnvironment(environment).map(\.0).sorted() == ["HTTPS_PROXY", "NO_PROXY"])
    }

    @Test func theRealBrokerRefusesToRunUnconfined() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: false)
        await #expect(throws: BrokerHostError.self) {
            _ = try await supervisor.attach(vmID: "vm-l04b4", runID: "run-1", grants: [])
        }
        let running = await supervisor.running
        #expect(!running)
        #expect(rig.diagnostics.contains("refused: koala-broker is not confined"), "\(rig.diagnostics)")
    }
}

/// A control message to the broker and its reply, through the JSON form
/// (Sendable) of `passthrough`.
private func send(_ supervisor: BrokerSupervisor, _ message: [String: String]) async throws -> [String: Any] {
    let reply = try await supervisor.passthrough(json: try JSONSerialization.data(withJSONObject: message))
    return (try JSONSerialization.jsonObject(with: reply) as? [String: Any]) ?? [:]
}

/// Sends one guest connection over a run's channel (as koala-net does) and
/// returns what the broker answers on it.
private func guestRequest(through channel: Int32, grant: String, _ request: String) throws -> String {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0 else { throw POSIXError(.EIO) }
    let (guest, broker) = (pair[0], pair[1])
    defer { close(guest) }
    guard sendWithDescriptor(channel, Array("{\"grant\":\"\(grant)\",\"id\":1}".utf8), descriptor: broker) else {
        throw POSIXError(.EPIPE)
    }
    _ = receiveWithDescriptor(channel, capacity: 64)  // the ack; then this copy may close
    close(broker)
    guard writeAll(guest, Array(request.utf8)) else { throw POSIXError(.EPIPE) }
    var response: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(guest, &buffer, buffer.count)
        if count <= 0 { break }
        response += buffer[0..<count]
    }
    return String(decoding: response, as: UTF8.self)
}

private func writePolicy(_ rig: BrokerRig, _ name: String, origin: String,
                         credential: String? = "key", pin: String? = nil,
                         rules: [[String: Any]] = [["method": "GET", "path": "/v1/models"]]) throws {
    var upstream: [String: Any] = ["origin": origin]
    if let pin { upstream["tlsPinSHA256"] = pin }
    var policy: [String: Any] = [
        "version": 2, "name": name, "upstream": upstream,
        "rules": rules,
        "requestHeaders": ["accept", "content-type"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ]
    if let credential {
        policy["keys"] = ["api": credential]
        policy["add"] = [["header": "authorization", "value": "Bearer {key:api}"]]
    }
    let url = URL(fileURLWithPath: rig.configuration.policies + "/" + name + ".json")
    try JSONSerialization.data(withJSONObject: policy).write(to: url)
    _ = chmod(url.path, 0o600)
}

/// A TCP listener on 127.0.0.1 (an ephemeral port), which never accepts.
private struct Listener {
    let descriptor: Int32
    let port: UInt16
    init() throws {
        let descriptor = socket(AF_INET, LibC.streamSocket, 0)
        self.descriptor = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
    }
    func close() { _ = LibC.close(descriptor) }
}

/// `program arguments` under `confinement` (or unconfined); its exit status.
private func confinedRun(_ program: String, _ arguments: [String], _ confinement: Confinement?) -> Int32 {
    let null = open("/dev/null", O_RDWR)
    defer { close(null) }
    let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { (value: String) in strdup(value) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let map: [(source: Int32, target: Int32)] = [(null, 0), (null, 1), (null, 2)]
    let started = confinement.map { spawnConfined(program, argv, envp, map: map, confinement: $0, pid: &pid) }
        ?? spawnMapped(program, argv, envp, map: map, pid: &pid)
    guard started == 0 else { return -1 }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
}

/// L10A: `program arguments` under `confinement` (or unconfined); its stdout.
private func confinedOutput(_ program: String, _ arguments: [String], _ confinement: Confinement?) -> String {
    var out: [Int32] = [0, 0]
    _ = pipe(&out)
    let null = open("/dev/null", O_RDWR)
    defer { close(null) }
    let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { (value: String) in strdup(value) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let map: [(source: Int32, target: Int32)] = [(null, 0), (out[1], 1), (null, 2)]
    let started = confinement.map { spawnConfined(program, argv, envp, map: map, confinement: $0, pid: &pid) }
        ?? spawnMapped(program, argv, envp, map: map, pid: &pid)
    close(out[1])
    var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
    while true { let n = read(out[0], &buffer, buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
    close(out[0])
    guard started == 0 else { return "spawn failed: \(started)" }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return String(decoding: data, as: UTF8.self)
}

/// `cat PATH` under `confinement`; its exit status.
private func confinedCat(_ path: String, _ confinement: Confinement) -> Int32 {
    let null = open("/dev/null", O_RDWR)
    defer { close(null) }
    let argv: [UnsafeMutablePointer<CChar>?] = ["/usr/bin/cat", path].map { (value: String) in strdup(value) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    guard spawnConfined("/usr/bin/cat", argv, envp, map: [(null, 0), (null, 1), (null, 2)],
                        confinement: confinement, pid: &pid) == 0 else { return -1 }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
}
#endif
