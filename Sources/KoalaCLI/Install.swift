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
        let quiet: Set<String> = ["Stopped", "Failed", "Deleted"]
        return try await runner.client.listVMs()
            .filter { !quiet.contains($0["observedState"] as? String ?? "") }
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
        Installer(layout: InstallLayout.standard(root: command.root), tools: SystemInstallTools(),
                  manager: CLIManagerControl(runner: self), progress: { say("koala: \($0)") })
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
                               "action": report.action, "runtimePulled": report.runtimePulled]))
            } else {
                let from = report.previousVersion.map { " (was \(TerminalText.escape($0)))" } ?? ""
                emit("Koala \(TerminalText.escape(report.version)) \(report.action)\(from); the manager is running")
            }
            return 0
        } catch let error as InstallError {
            say("koala: \(TerminalText.escape(error.description))"); return 1
        } catch {
            say("koala: install failed: \(TerminalText.escape("\(error)"))"); return 1
        }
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
            say("koala: \(TerminalText.escape(error.description))"); return 1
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
