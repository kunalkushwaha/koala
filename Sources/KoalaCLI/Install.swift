import KoalaSystem
import Foundation
import KoalaClient
import KoalaInstall

// `koala system install|uninstall` and `koala --version` (R02A).

/// The version in the payload `koala` runs from, or `dev`.
func installedVersion() -> String {
    let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
    guard let prefix = InstallPayload.prefix(ofExecutable: executable),
          let payload = try? InstallPayload.load(prefix: prefix) else { return "dev" }
    return payload.manifest.version
}

/// The installed manager through its API, for the installer.
struct CLIManagerControl: ManagerControl {
    let runner: Runner

    func reachable() async -> Bool { await runner.reachable() != nil }

    func liveVMs() async throws -> [String] {
        VMLiveness.live(try await runner.client.listVMs())
            .map { "\($0["name"] ?? $0["id"] ?? "?")" }
    }

    /// Kickstarts the verified job; gives up early once launchd reports
    /// that the manager exited (a refused state schema exits at once).
    func start(timeoutSeconds: Int) async -> Bool {
        guard (try? KoalaServiceController().kickstart()) != nil else { return false }
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        let began = Date()
        while Date() < deadline {
            if await reachable() { return true }
            if Date().timeIntervalSince(began) > 2, Self.exited() { return false }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    func stop(stopVMs: Bool) async -> ManagerStopOutcome {
        if !stopVMs, let live = try? await liveVMs(), !live.isEmpty { return .vmsRunning(live) }
        var command = runner.command
        command.stopVMs = stopVMs; command.json = false; command.timeoutSeconds = 300
        // The drain's progress goes to stderr: `--json` keeps stdout to its one document.
        flushStandardOutput()
        let saved = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        defer { flushStandardOutput(); dup2(saved, STDOUT_FILENO); close(saved) }
        do {
            let code = try await Runner(command: command, client: runner.client).systemStop()
            return code == 0 ? .stopped : .failed("system stop exited \(code)")
        } catch { return .failed("\(error)") }
    }

    /// `launchctl print` shows `state = not running` and a non-zero
    /// `last exit code` for a manager that ran and exited. (L06F2: on Linux,
    /// systemd reports the unit `failed`.)
    static func exited() -> Bool {
        #if os(Linux)
        return KoalaServiceController().exitedWithFailure()
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(InstallLayout.label)"]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard text.contains("state = not running") else { return false }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "last exit code", let code = Int(parts[1]), code != 0 { return true }
        }
        return false
        #endif
    }
}

extension Runner {
    func installer() -> Installer {
        #if os(Linux)
        var installer = Installer(
            layout: InstallLayout.standard(root: command.root), tools: SystemInstallTools(),
            manager: CLIManagerControl(runner: self),
            progress: { for line in CLIHelp.wrapLine("koala: \($0)", indent: 2) { say(line) } })
        installer.legacyCLIRoot = UserDataDirectory.legacyCLIRoot()  // L21 (#509)
        return installer
        #else
        Installer(layout: InstallLayout.standard(root: command.root), tools: SystemInstallTools(),
                  manager: CLIManagerControl(runner: self),
                  // C36A: wrapped at 100 columns; a runtime reference stays whole.
                  progress: { for line in CLIHelp.wrapLine("koala: \($0)", indent: 2) { say(line) } })
        #endif
    }

    func systemInstall() async -> Int32 {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        do {
            guard let prefix = InstallPayload.prefix(ofExecutable: executable) else {
                throw InstallError("INSTALL_PAYLOAD_INVALID", "koala is not in a release layout (PREFIX/bin/koala)")
            }
            let payload = try InstallPayload.load(prefix: prefix)
            let report = try await installer().install(payload, stopVMs: command.stopVMs,
                                                       registryLeafSHA256: command.registryLeafSHA256)
            if command.json {
                emit(jsonText(["version": report.version, "previousVersion": report.previousVersion.map { $0 as Any } ?? NSNull(),
                               "action": report.action, "runtimePulled": report.runtimePulled,
                               "runtimeRepaired": report.runtimeRepaired]))
            } else {
                let from = report.previousVersion.map { " (was \(TerminalText.escape($0)))" } ?? ""
                let repaired = report.runtimeRepaired ? "; the damaged runtime was pulled again" : ""
                for line in CLIHelp.wrapLine("Koala \(TerminalText.escape(report.version)) \(report.action)\(from)\(repaired); "
                                             + "the manager is running", indent: 2) { emit(line) }
                #if os(macOS)
                if let previous = report.previousVersion, previous != report.version { await checkBrokerCredentials() }
                #endif
            }
            return 0
        } catch let error as InstallError {
            // C36A: wrapped within 100 columns; a closing `Fix:` is whole on its own line.
            for line in OperationText.line("koala: \(TerminalText.escape(error.code))", reason: error.message) { say(line) }
            return 1
        } catch {
            say("koala: install failed: \(TerminalText.escape("\(error)"))"); return 1
        }
    }

    /// B01A2b2 (#218): the new koala-broker is a different program to macOS,
    /// which asks once whether it may use each credential. The user is at the
    /// terminal now, so the credentials are read here; the policies that
    /// still didn't load are listed with the reason.
    func checkBrokerCredentials() async {
        guard let listed = (try? await client.policies())?["policies"] as? [[String: Any]],
              PolicyListing.usesCredentials(listed) else { return }
        say(PolicyListing.checkNote)
        guard let policies = (try? await client.checkPolicies())?["policies"] as? [[String: Any]] else {
            say("koala: couldn't read the broker's credentials; the install is complete; check them: koala policy check")
            return
        }
        let reasons = PolicyListing.reasons(policies)
        if reasons.isEmpty { emit("Every broker policy loaded"); return }
        reasons.forEach(emit)
        emit("")
        emit("Ask again: koala policy check")
    }

    func systemUninstall() async -> Int32 {
        do {
            let report = try await installer().uninstall(stopVMs: command.stopVMs, purge: command.purge,
                                                         confirmed: command.yes)
            if command.json {
                emit(jsonText(["removed": report.removed, "retained": report.retained,
                               "keychainItemsDeleted": report.keychainItemsDeleted.map { $0 as Any } ?? NSNull(),
                               "note": report.note.map { $0 as Any } ?? NSNull()]))
            } else {
                emit("Koala is uninstalled")
                if !report.retained.isEmpty {
                    emit("kept (VMs, volumes, images and runtimes; `system uninstall --purge --yes` deletes them):")
                    for path in report.retained { emit("  \(TerminalText.escape(path))") }
                }
                #if os(Linux)
                // L09E: Linux keeps them in the login keyring (Secret Service), or in files the purge removed.
                if let count = report.keychainItemsDeleted { emit("deleted \(count) keyring item\(count == 1 ? "" : "s")") }
                #else
                if let count = report.keychainItemsDeleted { emit("deleted \(count) keychain items") }
                #endif
                if let note = report.note { emit(TerminalText.escape(note)) }
            }
            return 0
        } catch let error as InstallError {
            // C36A: wrapped within 100 columns; a closing `Fix:` is whole on its own line.
            for line in OperationText.line("koala: \(TerminalText.escape(error.code))", reason: error.message) { say(line) }
            return 1
        } catch {
            say("koala: uninstall failed: \(TerminalText.escape("\(error)"))"); return 1
        }
    }
}

extension Runner {
    /// L06F1: `koala system check`: the host's readiness. Exits 0 when ready.
    func systemCheck() -> Int32 {
        let checks = HostReadiness.checks()
        let ready = HostReadiness.ready(checks)
        let report: [String: Any] = ["ready": ready, "checks": checks.map(\.json)]
        if command.json { emit(jsonText(report)) } else { InspectRenderer.readiness(report).forEach(emit) }
        return ready ? 0 : 1
    }
}
