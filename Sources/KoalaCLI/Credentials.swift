import Darwin
import Foundation
import KoalaClient

// W09A3: `registry login|logout` and `secret set|inspect|rm`. Values come
// only from stdin or a no-echo terminal prompt, are held in one buffer that
// is zeroed after use, and never reach argv, URLs, JSON or output.

extension Runner {
    /// Reads the value, or reports why it cannot (exit 2) and returns nil.
    private func readValue(fromStdin: Bool, trimLine: Bool, prompt: String) -> [UInt8]? {
        do {
            var value: [UInt8]
            if fromStdin {
                value = try SecretInput.read(descriptor: STDIN_FILENO)
                if trimLine { SecretInput.trimLine(&value) }
            } else {
                value = try SecretInput.prompt(prompt) { interrupt.raised }
            }
            guard !value.isEmpty else { say("koala: the value is empty; nothing was sent"); return nil }
            return value
        } catch let failure as SecretInput.Failure {
            switch failure {
            case .empty: say("koala: the value is empty; nothing was sent")
            case .tooLarge: say("koala: the value exceeds 64 KiB; nothing was sent")
            case .noTerminal:
                say("koala: no terminal for the prompt; use \(command.verb == "secret-set" ? "--value-stdin" : "--password-stdin")")
            case .interrupted: say("koala: interrupted; nothing was sent")
            case .io(let reason): say("koala: \(reason)")
            }
            return nil
        } catch {
            say("koala: cannot read the value"); return nil
        }
    }

    /// `koala registry login REGISTRY --username U [--password-stdin] [--json]`
    func registryLogin() async throws -> Int32 {
        let registry = command.arguments[0], username = command.username ?? ""
        guard var password = readValue(fromStdin: command.passwordStdin, trimLine: true,
                                       prompt: "Password for \(username) at \(registry): ") else {
            return interrupt.raised ? 130 : 2
        }
        defer { SecretInput.wipe(&password) }
        guard let begun = try await submitOnce({
            try await client.beginRegistryLogin(registry: registry, username: username, idempotencyKey: $0)
        }), let uploadID = begun["uploadId"] as? String, let loginID = begun["registryId"] as? String else {
            return 3
        }
        var body = Data(password)
        defer { body.resetBytes(in: 0..<body.count) }
        var view: [String: Any]?
        for attempt in 1...3 where view == nil {
            do {
                view = try await client.uploadCredential(uploadID: uploadID, credential: body)
            } catch KoalaClientError.uncertain {
                // The upload is single-use: its status says whether it landed.
                if let status = try? await client.credentialUpload(id: uploadID),
                   status["state"] as? String == "completed" { view = status }
                else if attempt < 3 { try? await Task.sleep(for: .milliseconds(250 * attempt)) }
            } catch KoalaClientError.api(409, "CONFLICT", _, _, _, _) where attempt > 1 {
                // An earlier uncertain attempt did land.
                let status = try await client.credentialUpload(id: uploadID)
                guard status["state"] as? String == "completed" else { throw KoalaClientError.uncertain("credential upload") }
                view = status
            }
        }
        guard let view else {
            say("koala: the credential upload's outcome is unknown; registry login \(TerminalText.escape(loginID)) may be incomplete")
            return 3
        }
        say("logged in to \(TerminalText.escape(registry)) as \(TerminalText.escape(username)); " +
            "registry login \(TerminalText.escape(loginID))")
        say("use it with: koala image pull --registry-login \(TerminalText.escape(loginID)) REFERENCE")
        if command.json { emit(jsonText(view)) }
        return 0
    }

    /// `koala registry logout LOGIN_ID`
    func registryLogout() async throws -> Int32 {
        try await client.deleteRegistryLogin(id: command.arguments[0])
        say("forgot registry login \(TerminalText.escape(command.arguments[0])) on this host")
        return 0
    }

    /// `koala secret set NAME [--value-stdin] [--json]`: a whole-value
    /// replace, so an uncertain outcome is retried with the same bytes.
    func secretSet() async throws -> Int32 {
        let name = command.arguments[0]
        guard var value = readValue(fromStdin: command.valueStdin, trimLine: false,
                                    prompt: "Value for secret \(name): ") else {
            return interrupt.raised ? 130 : 2
        }
        defer { SecretInput.wipe(&value) }
        var body = Data(value)
        defer { body.resetBytes(in: 0..<body.count) }
        var lastReason = ""
        for attempt in 1...3 {
            do {
                let metadata = try await client.setSecret(name: name, value: body)
                say("secret \(TerminalText.escape(name)) version \(TerminalText.escape("\(metadata["version"] ?? "-")")) " +
                    "(\(metadata["byteCount"] ?? "-") bytes, updated \(TerminalText.escape("\(metadata["updatedAt"] ?? "-")")))")
                if command.json { emit(jsonText(metadata)) }
                return 0
            } catch KoalaClientError.uncertain(let reason) {
                lastReason = reason
                if attempt < 3 { try? await Task.sleep(for: .milliseconds(250 * attempt)) }
            }
        }
        say("koala: outcome unknown after 3 attempts (\(TerminalText.escape(lastReason))); " +
            "inspect the secret's version or set it again")
        return 3
    }

    /// `koala secret inspect NAME [--json]`: metadata only.
    func secretInspect() async throws -> Int32 {
        let metadata = try await client.secret(name: command.arguments[0])
        if command.json { emit(jsonText(metadata)); return 0 }
        for key in ["name", "version", "byteCount", "updatedAt"] {
            emit("\(key): \(TerminalText.escape("\(metadata[key] ?? "-")"))")
        }
        return 0
    }

    /// `koala secret rm NAME`: future injections stop; earlier guest copies remain.
    func secretRemove() async throws -> Int32 {
        try await client.deleteSecret(name: command.arguments[0])
        say("removed secret \(TerminalText.escape(command.arguments[0])) (copies already in guests are not retracted)")
        return 0
    }

    /// B01A2b: `koala credential set NAME [--value-stdin]`. The manager passes
    /// the value to koala-broker, which writes its own Keychain item.
    func credentialSet() async throws -> Int32 {
        let name = command.arguments[0]
        guard var value = readValue(fromStdin: command.valueStdin, trimLine: false,
                                    prompt: "Key for credential \(name): ") else {
            return interrupt.raised ? 130 : 2
        }
        defer { SecretInput.wipe(&value) }
        var body = Data(value)
        defer { body.resetBytes(in: 0..<body.count) }
        let reply = try await client.setCredential(name: name, value: body)
        say("credential \(TerminalText.escape(name)) stored for the broker")
        for error in (reply["errors"] as? [String]) ?? [] { say("koala: policy not loaded: \(TerminalText.escape(error))") }
        if command.json { emit(jsonText(reply)) }
        return 0
    }

    func credentialInspect() async throws -> Int32 {
        let reply = try await client.credential(name: command.arguments[0])
        if command.json { emit(jsonText(reply)); return 0 }
        emit("name: \(TerminalText.escape("\(reply["name"] ?? "-")"))")
        emit("exists: \(reply["exists"] ?? "-")")
        return 0
    }

    func credentialRemove() async throws -> Int32 {
        try await client.deleteCredential(name: command.arguments[0])
        say("removed credential \(TerminalText.escape(command.arguments[0]))")
        return 0
    }
}
