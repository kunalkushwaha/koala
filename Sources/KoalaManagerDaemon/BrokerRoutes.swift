import Foundation
import KoalaSystem
import KoalaAPI
import KoalaBroker
import KoalaCore
import KoalaNetwork

/// B01A2b: host-side broker credentials. The value passes through the manager
/// to koala-broker, which writes its own Keychain item (an item another
/// program created would need the keychain password before the broker could
/// read it). The manager never stores or logs it.
enum BrokerRoutes {
    static let maximumValueBytes = 4096

    static func make(broker: BrokerSupervisor?) -> [APIRoute] {
        [
            APIRoute(
                method: "POST", pathPattern: "/v1/broker/credentials/{name}",
                bodyPolicy: .binary(contentType: "application/octet-stream", maximumBytes: maximumValueBytes)
            ) { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty,
                      request.headers["content-encoding"] == nil else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                var value = request.body
                defer { value.resetBytes(in: value.indices) }
                var encoded = value.base64EncodedString()
                defer { encoded = "" }
                do {
                    let reply = try await call(broker, ["op": "credential-set", "name": name, "value": encoded])
                    return outcome(reply, request) {
                        .json(status: 200, CredentialView(name: name, exists: true,
                                                          policies: reply["policies"] as? [String] ?? [],
                                                          errors: reply["errors"] as? [String] ?? []),
                              headers: ["X-Request-ID": request.requestID])
                    }
                } catch { return unavailable(request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/credentials/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                do {
                    let reply = try await call(broker, ["op": "credential-exists", "name": name])
                    return outcome(reply, request) {
                        reply["exists"] as? Bool == true
                            ? .json(status: 200, CredentialView(name: name, exists: true, policies: nil, errors: nil),
                                    headers: ["X-Request-ID": request.requestID])
                            : notFound(request)
                    }
                } catch { return unavailable(request) }
            },
            APIRoute(method: "DELETE", pathPattern: "/v1/broker/credentials/{name}") { request in
                guard let name = request.pathParameters["name"], request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                do {
                    var reply = try await call(broker, ["op": "credential-delete", "name": name])
                    if reply["code"] as? String == "not_owner", deleteForeignItem(name) { reply = ["ok": true, "deleted": true] }
                    return outcome(reply, request) {
                        reply["deleted"] as? Bool == true
                            ? APIResponse(status: 204, headers: ["X-Request-ID": request.requestID])
                            : notFound(request)
                    }
                } catch { return unavailable(request) }
            },
        ] + policyRoutes(broker: broker)
    }

    // MARK: Policies (B01A2c)

    struct PolicyView: Encodable {
        let name: String
        let disabled: Bool
        let loaded: Bool?
        let error: String?
        let errors: [String]?
        let cancelled: Int?
        /// B01B1: the template the policy was made from (list only).
        var template: TemplateView? = nil
        /// B01A2b2: the credential it uses, and why it isn't loaded (list
        /// and check; `loaded` is known only while the broker runs).
        var credential: String? = nil
        /// C28F: every credential it uses, sorted (list only).
        var credentials: [String]? = nil
        var reason: String? = nil
    }

    struct TemplateView: Encodable {
        let name: String
        let version: Int
        let groups: [String]
    }

    struct PolicyList: Encodable { let policies: [PolicyView] }

    static func policyRoutes(broker: BrokerSupervisor?) -> [APIRoute] {
        [
            // Validated with koala-broker's own parser, stored mode 0600 under
            // the manager's broker directory, then pushed to a running broker.
            APIRoute(
                method: "PUT", pathPattern: "/v1/broker/policies/{name}",
                bodyPolicy: .binary(contentType: "application/json", maximumBytes: 64 * 1024)
            ) { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                do {
                    let policy = try BrokerPolicy.parse(request.body)
                    guard policy.name == name else { throw PolicyError("name does not match the path") }
                } catch {
                    return .failure(status: 400, code: "INVALID_POLICY", message: "\(error)", retryable: false,
                                    requestID: request.requestID)
                }
                let directory = broker.configuration.policies
                let path = directory + "/" + name + ".json"
                let temporary = path + ".tmp"
                guard FileManager.default.createFile(atPath: temporary, contents: request.body,
                                                     attributes: [.posixPermissions: 0o600]),
                      rename(temporary, path) == 0 else {
                    return .failure(status: 500, code: "POLICY_STORE_UNAVAILABLE", message: "Cannot store the policy.",
                                    retryable: true, requestID: request.requestID)
                }
                let errors = (try? await broker.pushPolicies()) ?? []
                let mine = errors.first { $0.hasPrefix(name + ": ") }
                let disabled = await broker.disabledPolicies().contains(name)
                let running = await broker.running
                return .json(status: 200, PolicyView(name: name, disabled: disabled, loaded: mine == nil && running,
                                                     error: mine.map { String($0.dropFirst(name.count + 2)) },
                                                     errors: nil, cancelled: nil),
                             headers: ["X-Request-ID": request.requestID])
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/policies") { request in
                guard request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                let notLoaded = try? await broker.notLoaded()
                return .json(status: 200, await listing(broker, notLoaded: notLoaded ?? nil),
                             headers: ["X-Request-ID": request.requestID])
            },
            // B01A2b2 (#218): read every credential again (macOS may ask
            // whether koala-broker may use one), then list.
            APIRoute(method: "POST", pathPattern: "/v1/broker/check") { request in
                guard request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                do {
                    let notLoaded = try await broker.checkPolicies()
                    return .json(status: 200, await listing(broker, notLoaded: notLoaded),
                                 headers: ["X-Request-ID": request.requestID])
                } catch { return unavailable(request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/policies/{name}") { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                // C28F: the stored bytes, readable or not (a version 1 file is upgraded from them).
                guard let data = try? BrokerPolicy.readFile(directory: broker.configuration.policies, name: name) else {
                    return notFound(request, "policy")
                }
                return APIResponse(status: 200, headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                                   body: data)
            },
            // B01F2: what the broker refused under this policy since it started
            // (memory only); reading doesn't start it.
            APIRoute(method: "GET", pathPattern: "/v1/broker/policies/{name}/refusals") { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                guard FileManager.default.fileExists(atPath: broker.configuration.policies + "/" + name + ".json") else {
                    return notFound(request, "policy")
                }
                let reply: Data?
                do { reply = try await broker.refusals(policy: name) } catch { return unavailable(request) }
                let object = reply.map { (try? BrokerJSON.object($0) as? [String: Any]) ?? [:] }
                return .json(status: 200, RefusalLog.view(policy: name, reply: object), headers: ["X-Request-ID": request.requestID])
            },
            APIRoute(method: "DELETE", pathPattern: "/v1/broker/policies/{name}") { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                let path = broker.configuration.policies + "/" + name + ".json"
                guard unlink(path) == 0 else { return notFound(request, "policy") }
                _ = try? await broker.pushPolicies()  // in-flight requests under it are cancelled
                return APIResponse(status: 204, headers: ["X-Request-ID": request.requestID])
            },
            APIRoute(method: "POST", pathPattern: "/v1/broker/policies/{name}/{action}") { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty,
                      let action = request.pathParameters["action"], action == "disable" || action == "enable" else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                // C29: only a stored policy is enabled or disabled; a name
                // recorded here would disable a policy added later.
                guard FileManager.default.fileExists(atPath: broker.configuration.policies + "/" + name + ".json") else {
                    return notFound(request, "policy")
                }
                do {
                    let cancelled = try await broker.setEnabled(name, action == "enable")
                    return .json(status: 200, PolicyView(name: name, disabled: action == "disable", loaded: nil, error: nil,
                                                         errors: nil, cancelled: cancelled),
                                 headers: ["X-Request-ID": request.requestID])
                } catch { return unavailable(request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/status") { request in
                guard request.query.isEmpty else { return invalid(request) }
                guard let broker else { return unavailable(request) }
                guard await broker.running else {
                    return APIResponse(status: 200, headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                                       body: Data(#"{"running":false,"runs":[]}"#.utf8))
                }
                do {
                    var reply = try await call(broker, ["op": "status"])
                    reply["running"] = true
                    reply["ok"] = nil
                    reply["notLoaded"] = nil  // B01A2b2: the policy list reports it
                    return APIResponse(status: 200, headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                                       body: try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]))
                } catch { return unavailable(request) }
            },
        ]
    }

    /// The stored policies; `notLoaded` (the broker's reasons) fills
    /// `loaded` and `reason`, and is nil when the broker isn't running.
    static func listing(_ broker: BrokerSupervisor, notLoaded: [String: String]?) async -> PolicyList {
        let directory = broker.configuration.policies
        let disabled = Set(await broker.disabledPolicies())
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        return PolicyList(policies: names.map { name -> PolicyView in
            var problem: String?
            var template: TemplateView?
            var credential: String?
            var credentials: [String]?
            do {
                let policy = try BrokerPolicy.load(directory: directory, name: name)
                template = policy.template.map { TemplateView(name: $0.name, version: $0.version, groups: $0.groups) }
                credential = policy.credentialName
                credentials = policy.credentialNames
            } catch let failure { problem = "\(failure)" }
            let reason = notLoaded?[name]
            return PolicyView(name: name, disabled: disabled.contains(name),
                              loaded: notLoaded.map { _ in problem == nil && reason == nil }, error: problem,
                              errors: nil, cancelled: nil, template: template, credential: credential,
                              credentials: credentials, reason: reason)
        })
    }

    /// B01A2b2: only an item's owner may delete it, and an earlier broker
    /// owns the items it made. The manager isn't sandboxed and deletes it as
    /// the purge does, with `security`. True if it was deleted.
    static func deleteForeignItem(_ name: String) -> Bool {
        #if canImport(Darwin)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["delete-generic-password", "-s", BrokerCredential.credentialService, "-a", name]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
        #else
        return false
        #endif
    }

    private static func call(_ broker: BrokerSupervisor, _ message: [String: Any]) async throws -> [String: Any] {
        let reply = try await broker.passthrough(json: try JSONSerialization.data(withJSONObject: message))
        // S02A2C: koala-broker's reply (a sandboxed, guest-facing process).
        return try BoundedJSON.object(reply) as? [String: Any] ?? [:]
    }

    struct CredentialView: Encodable {
        let name: String
        let exists: Bool
        let policies: [String]?
        let errors: [String]?
    }

    private static func outcome(_ reply: [String: Any], _ request: APIRequest,
                                _ success: () -> APIResponse) -> APIResponse {
        if reply["ok"] as? Bool == true { return success() }
        switch reply["code"] as? String {
        case "bad_message", "invalid_value":
            return .failure(status: 400, code: "INVALID_ARGUMENT",
                            message: "A broker credential name is 1-128 of A-Z a-z 0-9 . _ - and its value 8-4096 printable ASCII characters.",
                            retryable: false, requestID: request.requestID)
        default:
            return .failure(status: 500, code: "BROKER_KEYCHAIN_ERROR",
                            message: "koala-broker could not use the Keychain item.",
                            retryable: true, requestID: request.requestID)
        }
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(status: 400, code: "INVALID_ARGUMENT", message: "The broker credential request is invalid.",
                 retryable: false, requestID: request.requestID)
    }

    private static func notFound(_ request: APIRequest, _ what: String = "credential") -> APIResponse {
        .failure(status: 404, code: "NOT_FOUND", message: "No such broker \(what).",
                 retryable: false, requestID: request.requestID)
    }

    private static func unavailable(_ request: APIRequest) -> APIResponse {
        .failure(status: 503, code: "BROKER_UNAVAILABLE",
                 message: "koala-broker is not configured or could not be started.",
                 retryable: true, requestID: request.requestID)
    }
}
