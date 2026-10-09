import Foundation
import KoalaBroker
import KoalaClient

/// B01A2c: `koala policy …`, broker policies. The manager validates again
/// with the same parser before storing and pushing a policy.
extension Runner {
    private func readPolicyFile() throws -> (BrokerPolicy, Data) {
        let path = command.file!
        let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: path))
        guard data.count <= 64 * 1024 else { throw PolicyError("a policy file is at most 64 KiB") }
        return (try BrokerPolicy.parse(data), data)
    }

    func policyValidate() throws -> Int32 {
        do {
            let (policy, _) = try readPolicyFile()
            if command.json { emit(jsonText(["valid": true, "name": policy.name])) } else { emit("valid policy \(policy.name)") }
            return 0
        } catch let error as PolicyError {
            say("koala: invalid policy: \(TerminalText.escape(error.description))")
            return 1
        }
    }

    func policyAdd() async throws -> Int32 {
        let policy: BrokerPolicy, data: Data
        do { (policy, data) = try readPolicyFile() } catch let error as PolicyError {
            say("koala: invalid policy: \(TerminalText.escape(error.description))")
            return 1
        }
        let reply = try await client.putPolicy(name: policy.name, document: data)
        if command.json { emit(jsonText(reply)); return 0 }
        if let error = reply["error"] as? String {
            say("policy \(TerminalText.escape(policy.name)) stored, not loaded: \(TerminalText.escape(error))")
        } else {
            say("policy \(TerminalText.escape(policy.name)) stored" + ((reply["disabled"] as? Bool == true) ? " (disabled)" : ""))
        }
        return 0
    }

    func policyList() async throws -> Int32 {
        let reply = try await client.policies()
        if command.json { emit(jsonText(reply)); return 0 }
        for item in reply["policies"] as? [[String: Any]] ?? [] {
            let state = (item["disabled"] as? Bool == true) ? "disabled" : "enabled"
            let problem = (item["error"] as? String).map { "  invalid: \($0)" } ?? ""
            emit("\(TerminalText.escape("\(item["name"] ?? "-")"))  \(state)\(TerminalText.escape(problem))")
        }
        return 0
    }

    func policyInspect() async throws -> Int32 {
        emit(String(decoding: try await client.policy(name: command.arguments[0]), as: UTF8.self))
        return 0
    }

    func policyRemove() async throws -> Int32 {
        try await client.deletePolicy(name: command.arguments[0])
        say("removed policy \(TerminalText.escape(command.arguments[0]))")
        return 0
    }

    func policySetEnabled(_ enabled: Bool) async throws -> Int32 {
        let reply = try await client.setPolicy(name: command.arguments[0], enabled: enabled)
        if command.json { emit(jsonText(reply)); return 0 }
        let cancelled = reply["cancelled"] as? Int ?? 0
        say("policy \(TerminalText.escape(command.arguments[0])) \(enabled ? "enabled" : "disabled")"
            + (cancelled > 0 ? " (\(cancelled) in-flight requests cancelled)" : ""))
        return 0
    }

    func policyStatus() async throws -> Int32 {
        let reply = try await client.brokerStatus()
        if command.json { emit(jsonText(reply)); return 0 }
        guard reply["running"] as? Bool == true else { emit("koala-broker is not running"); return 0 }
        for run in reply["runs"] as? [[String: Any]] ?? [] {
            emit("vm \(TerminalText.escape("\(run["vm"] ?? "-")")) run \(TerminalText.escape("\(run["run"] ?? "-")"))")
            for grant in run["grants"] as? [[String: Any]] ?? [] {
                emit("  \(TerminalText.escape("\(grant["name"] ?? "-")")) (\(TerminalText.escape("\(grant["policy"] ?? "-")")))"
                     + " requests \(grant["requests"] ?? 0) refused \(grant["refused"] ?? 0) active \(grant["active"] ?? 0)")
            }
        }
        return 0
    }
}
