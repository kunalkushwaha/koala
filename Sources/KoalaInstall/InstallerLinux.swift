#if os(Linux)
import Crypto
import Foundation
import KoalaSystem

// L06F2: the installer's host steps on Linux. A systemd user unit replaces the
// launchd job; install.json's SHA-256s replace code signing; the host's
// readiness checks (L06F1) are the preflight.
extension Installer {
    /// The first failed readiness check refuses, with its one-line fix.
    func preflight() throws {
        if let failure = readiness().first(where: { $0.result == .fail }) {
            throw InstallError("INSTALL_UNSUPPORTED_HOST", "\(failure.name): \(failure.detail); \(failure.fix ?? "")")
        }
        guard layout.longestSocketPath <= InstallLayout.socketPathLimit else {
            throw InstallError("INSTALL_UNSUPPORTED_HOST",
                               "worker sockets under \(layout.runtimeRoot.path) would exceed the 104-byte socket path limit")
        }
        // The unit names paths unquoted (ManagerServiceUnit).
        for path in [layout.root.path, layout.plist.path, layout.runtimeRoot.path] + (layout.keyRoot.map { [$0.path] } ?? [])
        where path.contains(where: \.isWhitespace) {
            throw InstallError("INSTALL_UNSUPPORTED_HOST", "\(path) contains a space; install with a --root without spaces")
        }
    }

    /// The installed version named by the unit, nil when there is none; a
    /// unit this layout doesn't own is refused.
    func currentVersion() throws -> String? {
        var status = stat()
        guard lstat(layout.plist.path, &status) == 0 else { return nil }
        let foreign = InstallError("INSTALL_FOREIGN_INSTALLATION",
                                   "\(layout.plist.path) does not belong to an installation in \(layout.root.path); " +
                                   "remove it, or use the --root it was installed with")
        guard status.st_mode & S_IFMT == S_IFREG, let data = FileManager.default.contents(atPath: layout.plist.path),
              let unit = try? ManagerServiceUnit.parse(String(decoding: data, as: UTF8.self)),
              unit.configuration == layout.managerConfiguration.path else { throw foreign }
        let prefix = layout.versions.path + "/"
        guard unit.executable.hasPrefix(prefix) else { throw foreign }
        let rest = unit.executable.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard rest.count == 2, rest[1] == "koala-manager", InstallManifest.validVersion(String(rest[0])) else { throw foreign }
        return String(rest[0])
    }

    /// The payload's executables staged into `<version>.partial`, each owner
    /// only (0700) and checked against install.json.
    func stage(_ payload: InstallPayload) throws -> URL {
        try directory(layout.versions)
        let partial = layout.versions.appendingPathComponent(payload.manifest.version + ".partial", isDirectory: true)
        try? FileManager.default.removeItem(at: partial)
        try directory(partial)
        do {
            for source in Self.staged(payload) {
                let destination = partial.appendingPathComponent(URL(fileURLWithPath: source).lastPathComponent)
                try FileManager.default.copyItem(at: payload.url(source), to: destination)
                guard chmod(destination.path, 0o700) == 0 else { throw InstallError("INSTALL_FAILED", "chmod \(destination.path)") }
            }
            try verifyStaged(partial, payload: payload)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            if let error = error as? InstallError { throw error }
            throw InstallError("INSTALL_FAILED", "staging the binaries failed: \(error)")
        }
        return partial
    }

    static func staged(_ payload: InstallPayload) -> [String] {
        [InstallPayload.manager, InstallPayload.linuxNetworkHelper, InstallPayload.linuxExtractor]
            + (payload.hasBroker ? [InstallPayload.linuxBroker] : [])
            + (payload.hasHypervisorTools ? InstallPayload.linuxHypervisorTools : [])
    }

    /// Each staged executable: a private regular file whose SHA-256 is the
    /// one install.json lists for it.
    func verifyStaged(_ directory: URL, payload: InstallPayload) throws {
        for source in Self.staged(payload) {
            let name = URL(fileURLWithPath: source).lastPathComponent
            let path = directory.appendingPathComponent(name)
            var status = stat()
            guard lstat(path.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(),
                  status.st_mode & 0o077 == 0, status.st_mode & 0o100 != 0 else {
                throw InstallError("INSTALL_FAILED", "\(name) is not a private executable")
            }
            guard try InstallPayload.sha256(path) == payload.manifest.files[source] else {
                throw InstallError("INSTALL_FAILED", "\(name) does not match install.json")
            }
        }
    }

    func renderConfiguration(version: String, runtime: [String: Any], previous: [String: Any]?,
                             registryLeafSHA256: String?) throws -> Data {
        let binaries = layout.version(version)
        try directory(layout.runtimeRoot.deletingLastPathComponent())
        try directory(layout.runtimeRoot)
        for data in layout.dataRoots { try directory(data) }
        try directory(layout.logs)
        let manager = binaries.appendingPathComponent("koala-manager")
        var object: [String: Any] = [
            "schemaVersion": 1,
            "stateRoot": layout.root.appendingPathComponent("state").path,
            "storageRoot": layout.root.appendingPathComponent("storage").path,
            "artifactRoot": layout.root.appendingPathComponent("artifacts").path,
            "scratchRoot": layout.root.appendingPathComponent("scratch").path,
            "runtimeRoot": layout.runtimeRoot.path,
            // L06B: the worker's identity is its executable's digest.
            "workerCodeIdentifier": "sha256:" + (try InstallPayload.sha256(manager)),
            "imageExtractor": binaries.appendingPathComponent("koala-image-extractor").path,
            "networkHelper": binaries.appendingPathComponent("koala-net").path,
            // L08F3: each helper's identity, checked at each spawn.
            "imageExtractorIdentifier": "sha256:" + (try InstallPayload.sha256(
                binaries.appendingPathComponent("koala-image-extractor"))),
            "networkHelperIdentifier": "sha256:" + (try InstallPayload.sha256(binaries.appendingPathComponent("koala-net"))),
        ]
        let broker = binaries.appendingPathComponent("koala-broker")
        if FileManager.default.isExecutableFile(atPath: broker.path) {
            object["brokerHelper"] = broker.path
            object["brokerHelperIdentifier"] = "sha256:" + (try InstallPayload.sha256(broker))
        }
        // L06D1-L06D3a: the secret stores. A store chosen before is kept, so
        // secrets never seem to vanish when a keyring comes or goes; a first
        // install takes the Secret Service if the session has one.
        let keys = layout.keyRoot ?? layout.root.appendingPathComponent("keys")
        if let chosen = previous?["secrets"] {
            object["secrets"] = chosen
        } else if readiness().first(where: { $0.name == "secrets" })?.detail == HostReadiness.secretServiceDetail {
            object["secrets"] = ["store": "secret-service"]
        } else {
            object["secrets"] = ["store": "files", "root": layout.root.appendingPathComponent("secrets").path,
                                 "key": keys.appendingPathComponent("secret.key").path]
        }
        object["brokerCredentials"] = previous?["brokerCredentials"]
            ?? ["root": layout.root.appendingPathComponent("broker-secrets").path,
                "key": keys.appendingPathComponent("broker/secret.key").path]
        for key in ["logs", "audit", "maximumActiveConnections", "registryLeafSHA256"] {
            if let value = previous?[key] { object[key] = value }
        }
        if let registryLeafSHA256 { object["registryLeafSHA256"] = registryLeafSHA256 }
        object.merge(runtime) { _, new in new }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    func renderService(version: String) throws -> Data {
        Data(ManagerServiceUnit(executable: layout.version(version).appendingPathComponent("koala-manager").path,
                                configuration: layout.managerConfiguration.path,
                                log: layout.logs.appendingPathComponent("manager.log").path).text.utf8)
    }

    /// Stops the manager (it keeps its workers: KillMode=process) and waits
    /// up to 10 s for systemd to report it inactive.
    func unload() async {
        _ = tools.systemctl(["stop", ManagerServiceUnit.name])
        for _ in 0..<40 {
            if tools.systemctl(["is-active", "--quiet", ManagerServiceUnit.name]).status != 0 { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// systemd reads the written unit; the manager starts on demand
    /// (`manager.start`, like launchd's kickstart).
    func bootstrap() async -> (status: Int32, output: String) {
        tools.systemctl(["daemon-reload"])
    }
}
#endif
