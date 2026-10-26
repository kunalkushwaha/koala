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
                    let reply = try await call(broker, ["op": "credential-delete", "name": name])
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
                let directory = broker.configuration.policies
                let disabled = Set(await broker.disabledPolicies())
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                    .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
                let views = names.map { name -> PolicyView in
                    var problem: String?
                    var template: TemplateView?
                    do {
                        let policy = try BrokerPolicy.load(directory: directory, name: name)
                        template = policy.template.map { TemplateView(name: $0.name, version: $0.version, groups: $0.groups) }
                    } catch let failure { problem = "\(failure)" }
                    return PolicyView(name: name, disabled: disabled.contains(name), loaded: nil, error: problem,
                                      errors: nil, cancelled: nil, template: template)
                }
                return .json(status: 200, PolicyList(policies: views), headers: ["X-Request-ID": request.requestID])
            },
            APIRoute(method: "GET", pathPattern: "/v1/broker/policies/{name}") { request in
                guard let name = request.pathParameters["name"], validName(name), request.query.isEmpty else {
                    return invalid(request)
                }
                guard let broker else { return unavailable(request) }
                let path = broker.configuration.policies + "/" + name + ".json"
                guard (try? BrokerPolicy.load(directory: broker.configuration.policies, name: name)) != nil,
                      let data = FileManager.default.contents(atPath: path) else { return notFound(request, "policy") }
                return APIResponse(status: 200, headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                                   body: data)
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
                    return APIResponse(status: 200, headers: ["Content-Type": "application/json", "X-Request-ID": request.requestID],
                                       body: try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]))
                } catch { return unavailable(request) }
            },
        ]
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
