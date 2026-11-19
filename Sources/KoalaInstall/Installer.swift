import KoalaSystem
import Foundation

/// Where an installation lives (R02A). `root` holds binaries and data; the
/// runtime root is the short private directory for worker sockets:
/// `~/.koala/run`, because a run's `execution.sock` must fit the 104-byte
/// `sun_path` (under the per-user temporary directory it would be 109).
public struct InstallLayout: Sendable {
    public static let label = "dev.koala.manager"
    public let root: URL
    /// The service definition: the launchd job's plist on macOS, the systemd
    /// user unit on Linux (L06F2).
    public let plist: URL
    public let runtimeRoot: URL
    /// Keychain items are not namespaced by root: only the default root's
    /// purge deletes them.
    public let isDefaultRoot: Bool
    /// L06F2 (Linux): `$XDG_CONFIG_HOME/koala`, where the secret stores' keys
    /// live, apart from the data (L06D1, L06D3a).
    public let keyRoot: URL?

    public init(root: URL, plist: URL, runtimeRoot: URL, isDefaultRoot: Bool, keyRoot: URL? = nil) {
        self.root = root.standardizedFileURL; self.plist = plist
        self.runtimeRoot = runtimeRoot; self.isDefaultRoot = isDefaultRoot; self.keyRoot = keyRoot
    }

    public var serviceFile: URL { plist }

    #if os(Linux)
    /// L06F2: the XDG layout. Data in `$XDG_DATA_HOME/koala`, the unit in
    /// `$XDG_CONFIG_HOME/systemd/user`, keys in `$XDG_CONFIG_HOME/koala`,
    /// sockets in `$XDG_RUNTIME_DIR/koala`.
    public static func standard(root: String?) -> InstallLayout {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        func xdg(_ name: String, _ fallback: String) -> URL {
            environment[name].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
                ?? home.appendingPathComponent(fallback, isDirectory: true)
        }
        let data = xdg("XDG_DATA_HOME", ".local/share"), config = xdg("XDG_CONFIG_HOME", ".config")
        let runtime = environment["XDG_RUNTIME_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/run/user/\(getuid())"
        let defaultRoot = data.appendingPathComponent("koala", isDirectory: true)
        let chosen = root.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultRoot
        let isDefault = chosen.standardizedFileURL.path == defaultRoot.standardizedFileURL.path
        return InstallLayout(
            root: chosen,
            plist: config.appendingPathComponent("systemd/user/\(ManagerServiceUnit.name)"),
            runtimeRoot: URL(fileURLWithPath: runtime + "/koala/run", isDirectory: true),
            isDefaultRoot: isDefault,
            keyRoot: isDefault ? config.appendingPathComponent("koala", isDirectory: true)
                               : chosen.appendingPathComponent("keys", isDirectory: true))
    }
    #else
    public static func standard(root: String?) -> InstallLayout {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultRoot = home.appendingPathComponent("Library/Application Support/Koala", isDirectory: true)
        let chosen = root.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultRoot
        return InstallLayout(
            root: chosen,
            plist: home.appendingPathComponent("Library/LaunchAgents/\(label).plist"),
            runtimeRoot: home.appendingPathComponent(".koala/run", isDirectory: true),
            isDefaultRoot: chosen.standardizedFileURL.path == defaultRoot.standardizedFileURL.path)
    }
    #endif

    /// The longest socket a run creates: `<runtimeRoot>/<run UUID>/execution.sock`.
    public var longestSocketPath: Int { runtimeRoot.path.utf8.count + 1 + 36 + "/execution.sock".utf8.count }
    public static let socketPathLimit = 103  // sun_path is 104 bytes, NUL-terminated

    public var versions: URL { root.appendingPathComponent("versions", isDirectory: true) }
    public func version(_ name: String) -> URL { versions.appendingPathComponent(name, isDirectory: true) }
    public var managerConfiguration: URL { root.appendingPathComponent("manager.json") }
    public var installState: URL { root.appendingPathComponent("install-state.json") }
    public var downloads: URL { root.appendingPathComponent("downloads", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    /// Kept by a plain uninstall: VMs, volumes, images and runtimes.
    public var dataRoots: [URL] { ["state", "storage", "artifacts", "scratch"].map { root.appendingPathComponent($0) } }
}

/// Host programs and stores, injected so tests can script them.
public protocol InstallTools {
    /// Runs `/usr/bin/codesign`; throws on a non-zero exit; returns stdout.
    func codesign(_ arguments: [String]) throws -> Data
    func launchctl(_ arguments: [String]) -> (status: Int32, output: String)
    /// L06F2 (Linux): runs `systemctl --user ARGUMENTS`.
    func systemctl(_ arguments: [String]) -> (status: Int32, output: String)
    func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws
    /// Returns the `manager.json` runtime keys (R01B import).
    func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any]
    /// C36 (#398): nil when the installed runtime (`manager.json`'s runtime
    /// keys) matches its digests in the artifact root; else what failed.
    func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String?
    /// Deletes Koala's registry logins, guest secrets and (macOS) the broker's
    /// API keys; returns the count.
    func deleteKeychainItems() throws -> Int
}

public enum ManagerStopOutcome: Equatable {
    case stopped
    case vmsRunning([String])
    case failed(String)
}

/// The installed manager, reached through its API (the CLI provides it).
public protocol ManagerControl {
    func reachable() async -> Bool
    /// Names of VMs that are not Stopped, Failed or Deleted.
    func liveVMs() async throws -> [String]
    /// Kickstarts the installed job and waits for the API.
    func start(timeoutSeconds: Int) async -> Bool
    func stop(stopVMs: Bool) async -> ManagerStopOutcome
}

public struct InstallReport: Equatable {
    public let version: String
    public let previousVersion: String?
    /// `installed`, `upgraded` (any version change) or `unchanged`.
    public let action: String
    public let runtimePulled: Bool
    /// C36 (#398): the installed runtime failed its check, and was pulled
    /// again and replaced.
    public var runtimeRepaired = false
}

public struct UninstallReport: Equatable {
    public let removed: [String]
    public let retained: [String]
    public let keychainItemsDeleted: Int?
    public let note: String?
}

public struct Installer {
    public let layout: InstallLayout
    public let tools: InstallTools
    public let manager: ManagerControl
    public let progress: (String) -> Void
    /// Readiness bound for a newly installed manager.
    public var startTimeoutSeconds = 120
    #if os(Linux)
    /// L06F2: the host's readiness checks (L06F1); tests script them.
    public var readiness: @Sendable () -> [ReadinessCheck] = { HostReadiness.checks() }
    /// L21 (#509): the Mac-style folder where rc.3 and earlier kept the CLI's
    /// templates and transfer state on Linux. A default root's purge deletes
    /// Koala's entries in it. Nil (the default) leaves it alone; the CLI sets
    /// it for the standard layout.
    public var legacyCLIRoot: URL?
    #endif

    public init(layout: InstallLayout, tools: InstallTools, manager: ManagerControl,
                progress: @escaping (String) -> Void = { _ in }) {
        self.layout = layout; self.tools = tools; self.manager = manager; self.progress = progress
    }

    // MARK: Install

    public func install(_ payload: InstallPayload, stopVMs: Bool, registryLeafSHA256: String?) async throws -> InstallReport {
        try preflight()
        try payload.verify()
        // A foreign plist is refused before anything is created.
        let existing = try currentVersion()
        try prepareRoot()
        let version = payload.manifest.version
        let state = readInstallState()
        let target = layout.version(version)
        // C36 (#398): an installed runtime whose files fail their check is
        // pulled again, even when the release names the same one.
        let artifacts = layout.root.appendingPathComponent("artifacts")
        let damage = state?.runtime.flatMap { $0.isEmpty ? nil : tools.runtimeDamage($0, artifactRoot: artifacts) }

        // Same version, same runtime, valid binaries: only make sure it runs.
        if existing == version, state?.runtimeReference == payload.manifest.runtimeReference, damage == nil,
           (try? verifyStaged(target, payload: payload)) != nil {
            if await manager.reachable() { return InstallReport(version: version, previousVersion: existing,
                                                                action: "unchanged", runtimePulled: false) }
            guard await manager.start(timeoutSeconds: startTimeoutSeconds) else {
                throw InstallError("INSTALL_START_FAILED", "Koala \(version) is installed but did not start; \(logTail())")
            }
            return InstallReport(version: version, previousVersion: existing, action: "unchanged", runtimePulled: false)
        }

        // Refuse live VMs before any work; the old manager must answer.
        if existing != nil {
            if !(await manager.reachable()) {
                progress("starting the installed manager to check for running VMs")
                guard await manager.start(timeoutSeconds: 60) else {
                    throw InstallError("INSTALL_MANAGER_UNAVAILABLE",
                                       "the installed manager did not start, so running VMs cannot be checked; nothing was changed")
                }
            }
            let live = try await manager.liveVMs()
            if !live.isEmpty && !stopVMs { throw vmsRunning(live, repairing: damage != nil && existing == version) }
        }

        // Stage binaries and download the runtime while the old version serves.
        let staged = try stage(payload)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staged) } }
        let trust = payload.manifest.trust.compactMapValues { Data(base64Encoded: $0) }
        let oldConfiguration = try? InstallPayload.readRegularFile(layout.managerConfiguration)
        let oldObject = oldConfiguration.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        // Only an explicit pin applies to the runtime pull: a pin kept in
        // manager.json is the user's setting for image pulls.
        let pin = registryLeafSHA256
        var download: URL?
        if state?.runtimeReference != payload.manifest.runtimeReference || state?.runtime == nil || damage != nil {
            try directory(layout.downloads)
            let output = layout.downloads.appendingPathComponent(UUID().uuidString.lowercased())
            if damage != nil, state?.runtimeReference == payload.manifest.runtimeReference {
                // C36A: what failed (a digest) doesn't help a person; the line stays short.
                progress("the installed runtime is damaged; pulling it again")
            }
            progress("pulling the runtime \(payload.manifest.runtimeReference)")
            do {
                try await tools.pullRuntime(reference: payload.manifest.runtimeReference, trust: trust,
                                            pinnedLeafSHA256: pin, output: output)
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw InstallError("INSTALL_RUNTIME_FAILED", "the runtime could not be pulled and verified: \(error)")
            }
            download = output
        }
        defer { if let download { try? FileManager.default.removeItem(at: download) } }

        // From here the running installation changes.
        if existing != nil {
            switch await manager.stop(stopVMs: stopVMs) {
            case .stopped: break
            case .vmsRunning(let names):
                throw vmsRunning(names, repairing: damage != nil && existing == version)
            case .failed(let reason):
                throw InstallError("INSTALL_MANAGER_UNAVAILABLE", "the installed manager did not stop: \(reason)")
            }
        }
        await unload()
        let oldPlist = try? Data(contentsOf: layout.plist)
        try replace(target, with: staged)
        published = true

        var runtime = state?.runtime ?? [:]
        if let download {
            for data in layout.dataRoots { try directory(data) }
            do {
                runtime = try await tools.importRuntime(release: download, trust: trust, artifactRoot: artifacts,
                                                        stateRoot: layout.root.appendingPathComponent("state"))
            } catch {
                try await rollback(oldPlist: oldPlist, oldConfiguration: oldConfiguration,
                                   failedVersion: version, previous: existing)
                throw InstallError("INSTALL_RUNTIME_FAILED", "the runtime could not be imported: \(error)")
            }
        }

        let configuration = try renderConfiguration(version: version, runtime: runtime, previous: oldObject,
                                                    registryLeafSHA256: registryLeafSHA256)
        try writeAtomically(configuration, to: layout.managerConfiguration, mode: 0o600)
        try writeAtomically(try renderService(version: version), to: layout.plist, mode: 0o644)
        let (status, output) = await bootstrap()
        let started = status == 0 ? await manager.start(timeoutSeconds: startTimeoutSeconds) : false
        guard started else {
            let reason = status == 0 ? "the manager did not become ready; \(logTail())"
                                     : "launchctl bootstrap failed: \(output)"
            let restored = try await rollback(oldPlist: oldPlist, oldConfiguration: oldConfiguration,
                                              failedVersion: version, previous: existing)
            throw InstallError("INSTALL_START_FAILED", "Koala \(version) did not start (\(reason)); " +
                               (restored ? "Koala \(existing ?? "") is running again" : "nothing is running"))
        }

        try writeInstallState(InstallState(version: version, runtimeReference: payload.manifest.runtimeReference,
                                           runtime: runtime))
        prune(keep: [version, existing].compactMap { $0 })
        return InstallReport(version: version, previousVersion: existing,
                             action: existing == nil ? "installed" : (existing == version ? "unchanged" : "upgraded"),
                             runtimePulled: download != nil,
                             runtimeRepaired: damage != nil && state?.runtimeReference == payload.manifest.runtimeReference)
    }

    /// C36A: a repair says why the same version must stop VMs (the Mac's
    /// check of C36, #405), with what changed and the whole fix.
    func vmsRunning(_ names: [String], repairing: Bool) -> InstallError {
        let list = names.joined(separator: ", ")
        guard repairing else {
            return InstallError("INSTALL_VMS_RUNNING", "VMs are running (\(list)); use --stop-vms to stop them")
        }
        return InstallError("INSTALL_VMS_RUNNING", "the installed runtime is damaged and must be pulled again, "
                            + "but VMs are running (\(list)); nothing was changed. Fix: koala system install --stop-vms")
    }

    /// Puts the previous plist and configuration back and starts them.
    /// Returns whether a previous version is running again.
    @discardableResult
    func rollback(oldPlist: Data?, oldConfiguration: Data?, failedVersion: String, previous: String?) async throws -> Bool {
        await unload()
        if let oldConfiguration { try writeAtomically(oldConfiguration, to: layout.managerConfiguration, mode: 0o600) }
        else { try? FileManager.default.removeItem(at: layout.managerConfiguration) }
        if previous != failedVersion { try? FileManager.default.removeItem(at: layout.version(failedVersion)) }
        guard let oldPlist else { try? FileManager.default.removeItem(at: layout.plist); return false }
        try writeAtomically(oldPlist, to: layout.plist, mode: 0o644)
        guard await bootstrap().status == 0 else { return false }
        return await manager.start(timeoutSeconds: 60)
    }

    // MARK: Uninstall

    public func uninstall(stopVMs: Bool, purge: Bool, confirmed: Bool) async throws -> UninstallReport {
        guard geteuid() != 0 else { throw InstallError("INSTALL_UNSUPPORTED_HOST", "run as your user, not root") }
        if purge && !confirmed {
            var doomed = [layout.root.path]
            #if os(Linux)
            if let keys = layout.keyRoot { doomed.append(keys.path) }
            if layout.isDefaultRoot { doomed.append("Koala registry logins and guest secrets in your keyring") }
            if layout.isDefaultRoot, let base = legacyCLIRoot, legacyCLIEntries()?.isEmpty == false {
                doomed.append("rc.3's \(base.path) (templates, copy state)")
            }
            #else
            if layout.isDefaultRoot {
                doomed.append("Koala registry logins, guest secrets and broker API keys in the login keychain")
            }
            #endif
            throw InstallError("INSTALL_PURGE_NEEDS_YES",
                               "--purge deletes \(doomed.joined(separator: " and ")); add --yes to confirm")
        }
        let existing = try currentVersion()
        if existing != nil || FileManager.default.fileExists(atPath: layout.plist.path) {
            if !(await manager.reachable()) {
                guard await manager.start(timeoutSeconds: 60) else {
                    throw InstallError("INSTALL_MANAGER_UNAVAILABLE",
                                       "the installed manager did not start, so running VMs cannot be stopped; nothing was changed")
                }
            }
            switch await manager.stop(stopVMs: stopVMs) {
            case .stopped: break
            case .vmsRunning(let names):
                throw InstallError("INSTALL_VMS_RUNNING",
                                   "VMs are running (\(names.joined(separator: ", "))); use --stop-vms to stop them")
            case .failed(let reason):
                throw InstallError("INSTALL_MANAGER_UNAVAILABLE", "the manager did not stop: \(reason)")
            }
            await unload()
        }
        var removed: [String] = []
        for url in [layout.plist, layout.versions, layout.downloads, layout.managerConfiguration,
                    layout.installState, layout.logs, layout.runtimeRoot]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url); removed.append(url.path)
        }
        rmdir(layout.runtimeRoot.deletingLastPathComponent().path)  // only if empty
        guard purge else {
            let retained = layout.dataRoots.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.path)
            return UninstallReport(removed: removed, retained: retained, keychainItemsDeleted: nil, note: nil)
        }
        // The keychain goes first (R02D): if it fails, the data root is still
        // there and running the purge again finishes the job.
        let keychainItemsDeleted = layout.isDefaultRoot ? try tools.deleteKeychainItems() : nil
        if FileManager.default.fileExists(atPath: layout.root.path) {
            try FileManager.default.removeItem(at: layout.root); removed.append(layout.root.path)
        }
        // L06F2: the secret stores' keys, kept apart from the data.
        if let keys = layout.keyRoot, FileManager.default.fileExists(atPath: keys.path) {
            try FileManager.default.removeItem(at: keys); removed.append(keys.path)
        }
        #if os(Linux)
        // L21 (#509): rc.3's Mac-style folder for the CLI's state.
        if layout.isDefaultRoot, let legacy = legacyCLIEntries(), let base = legacyCLIRoot {
            for url in legacy {
                try FileManager.default.removeItem(at: url); removed.append(url.path)
            }
            // The folder and its parents go only if nothing else is in them.
            var folder = base
            for _ in 0..<3 {
                guard rmdir(folder.path) == 0 else { break }
                removed.append(folder.path)
                folder = folder.deletingLastPathComponent()
            }
        }
        #endif
        guard layout.isDefaultRoot else {
            return UninstallReport(removed: removed, retained: [], keychainItemsDeleted: nil,
                                   note: "keychain items are kept: they belong to the default root, not \(layout.root.path)")
        }
        return UninstallReport(removed: removed, retained: [], keychainItemsDeleted: keychainItemsDeleted, note: nil)
    }

    #if os(Linux)
    /// L21: the legacy folder's entries that are there (an entry that is a
    /// link is the link), or nil without a legacy root. A legacy folder that
    /// isn't a real directory (a link, say) has none: nothing is followed.
    func legacyCLIEntries() -> [URL]? {
        guard let base = legacyCLIRoot else { return nil }
        var status = stat()
        guard lstat(base.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return [] }
        return UserDataDirectory.legacyCLIEntries.map { base.appendingPathComponent($0) }
            .filter { lstat($0.path, &status) == 0 }
    }
    #endif

    // MARK: Steps

#if !os(Linux)
    var jobTarget: String { "gui/\(getuid())/\(InstallLayout.label)" }

    /// `bootout` returns before launchd has removed the job; a bootstrap in
    /// that window fails with EIO (5). Wait up to 10 s for the job to go.
    func unload() async {
        _ = tools.launchctl(["bootout", jobTarget])
        for _ in 0..<40 {
            if tools.launchctl(["print", jobTarget]).status != 0 { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Bootstraps the plist, retrying a transient failure up to three times.
    func bootstrap() async -> (status: Int32, output: String) {
        var result = tools.launchctl(["bootstrap", "gui/\(getuid())", layout.plist.path])
        for _ in 0..<2 where result.status != 0 {
            try? await Task.sleep(for: .seconds(1))
            result = tools.launchctl(["bootstrap", "gui/\(getuid())", layout.plist.path])
        }
        return result
    }

    func preflight() throws {
        guard geteuid() != 0 else { throw InstallError("INSTALL_UNSUPPORTED_HOST", "run as your user, not root") }
        #if canImport(Darwin) && !arch(arm64)
        throw InstallError("INSTALL_UNSUPPORTED_HOST", "Koala needs an Apple silicon Mac")
        #endif
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else {
            throw InstallError("INSTALL_UNSUPPORTED_HOST", "Koala needs macOS 26 or later")
        }
        guard layout.longestSocketPath <= InstallLayout.socketPathLimit else {
            throw InstallError("INSTALL_UNSUPPORTED_HOST",
                               "worker sockets under \(layout.runtimeRoot.path) would exceed the 104-byte socket path limit")
        }
    }
#endif

    /// The root is created owner-only, or must already be owner-only.
    func prepareRoot() throws {
        var status = stat()
        if lstat(layout.root.path, &status) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
                throw InstallError("INSTALL_ROOT_UNSAFE",
                                   "\(layout.root.path) must be a directory owned by you with mode 0700")
            }
        } else {
            #if os(Linux)
            // L06F3: on a fresh account `~/.local/share` may not exist yet;
            // the XDG base directory spec creates a missing one with 0700.
            let parent = layout.root.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
            }
            #endif
            guard mkdir(layout.root.path, 0o700) == 0 else {
                throw InstallError("INSTALL_ROOT_UNSAFE", "cannot create \(layout.root.path): errno \(errno)")
            }
        }
    }

#if !os(Linux)
    /// The installed version named by the plist, nil when there is no
    /// plist; a plist this layout doesn't own is refused.
    func currentVersion() throws -> String? {
        var status = stat()
        guard lstat(layout.plist.path, &status) == 0 else { return nil }
        let foreign = InstallError("INSTALL_FOREIGN_INSTALLATION",
                                   "\(layout.plist.path) does not belong to an installation in \(layout.root.path); " +
                                   "remove it, or use the --root it was installed with")
        guard status.st_mode & S_IFMT == S_IFREG, let data = FileManager.default.contents(atPath: layout.plist.path),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              object["Label"] as? String == InstallLayout.label,
              let arguments = object["ProgramArguments"] as? [String], arguments.count == 3,
              arguments[1] == "--config", arguments[2] == layout.managerConfiguration.path else { throw foreign }
        let prefix = layout.versions.path + "/"
        guard arguments[0].hasPrefix(prefix) else { throw foreign }
        let rest = arguments[0].dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard rest.count == 2, rest[1] == "koala-manager", InstallManifest.validVersion(String(rest[0])) else { throw foreign }
        return String(rest[0])
    }

    /// Copies the manager, helper and extractor into `<version>.partial`,
    /// re-signs them ad hoc and checks the result.
    func stage(_ payload: InstallPayload) throws -> URL {
        try directory(layout.versions)
        let partial = layout.versions.appendingPathComponent(payload.manifest.version + ".partial", isDirectory: true)
        try? FileManager.default.removeItem(at: partial)
        try directory(partial)
        do {
            let sources = [InstallPayload.manager, InstallPayload.networkHelper, InstallPayload.extractorApp]
                + (payload.hasBroker ? [InstallPayload.brokerApp] : [])
            for source in sources {
                let destination = partial.appendingPathComponent(URL(fileURLWithPath: source).lastPathComponent)
                try FileManager.default.copyItem(at: payload.url(source), to: destination)
            }
            for signing in signings(partial, payload: payload) {
                progress("signing \(signing.path.lastPathComponent)")
                var arguments = ["--force", "--sign", "-", "--timestamp=none", "--identifier", signing.identifier]
                if let entitlements = signing.entitlements { arguments += ["--entitlements", entitlements.path] }
                _ = try tools.codesign(arguments + [signing.path.path])
            }
            try verifyStaged(partial, payload: payload)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            if let error = error as? InstallError { throw error }
            throw InstallError("INSTALL_SIGNING_FAILED", "staging the binaries failed: \(error)")
        }
        return partial
    }

    struct Signing { let path: URL; let identifier: String; let entitlements: URL? }

    func signings(_ directory: URL, payload: InstallPayload) -> [Signing] {
        [Signing(path: directory.appendingPathComponent("koala-manager"), identifier: InstallLayout.label,
                 entitlements: payload.url(InstallPayload.workerEntitlements)),
         Signing(path: directory.appendingPathComponent("KoalaNet.app"), identifier: "dev.koala.network-helper",
                 entitlements: payload.url(InstallPayload.networkEntitlements)),
         Signing(path: directory.appendingPathComponent("KoalaImageExtractor.app"), identifier: "dev.koala.image-extractor",
                 entitlements: payload.url(InstallPayload.extractorEntitlements))]
            + (payload.hasBroker
                ? [Signing(path: directory.appendingPathComponent("KoalaBroker.app"), identifier: "dev.koala.broker",
                           entitlements: payload.url(InstallPayload.brokerEntitlements))]
                : [])
    }

    /// Strict signature validity, and exactly the payload's entitlements.
    func verifyStaged(_ directory: URL, payload: InstallPayload) throws {
        for signing in signings(directory, payload: payload) {
            do {
                _ = try tools.codesign(["--verify", "--strict", signing.path.path])
                let shown = try tools.codesign(["--display", "--entitlements", "-", "--xml", signing.path.path])
                let observed = shown.isEmpty ? [:]
                    : (try PropertyListSerialization.propertyList(from: shown, format: nil) as? NSDictionary) ?? [:]
                let expected = try signing.entitlements.map {
                    try PropertyListSerialization.propertyList(from: Data(contentsOf: $0), format: nil) as? NSDictionary ?? [:]
                } ?? [:]
                guard observed.isEqual(expected) else {
                    throw InstallError("INSTALL_SIGNING_FAILED",
                                       "\(signing.path.lastPathComponent) does not carry the expected entitlements")
                }
            } catch let error as InstallError { throw error }
            catch { throw InstallError("INSTALL_SIGNING_FAILED", "\(signing.path.lastPathComponent): \(error)") }
        }
    }
#endif

    func replace(_ target: URL, with staged: URL) throws {
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        guard rename(staged.path, target.path) == 0 else {
            throw InstallError("INSTALL_FAILED", "cannot publish \(target.path): errno \(errno)")
        }
    }

#if !os(Linux)
    func renderConfiguration(version: String, runtime: [String: Any], previous: [String: Any]?,
                             registryLeafSHA256: String?) throws -> Data {
        let binaries = layout.version(version)
        try directory(layout.runtimeRoot.deletingLastPathComponent())
        try directory(layout.runtimeRoot)
        for data in layout.dataRoots { try directory(data) }
        try directory(layout.logs)
        var object: [String: Any] = [
            "schemaVersion": 1,
            "stateRoot": layout.root.appendingPathComponent("state").path,
            "storageRoot": layout.root.appendingPathComponent("storage").path,
            "artifactRoot": layout.root.appendingPathComponent("artifacts").path,
            "scratchRoot": layout.root.appendingPathComponent("scratch").path,
            "runtimeRoot": layout.runtimeRoot.path,
            "workerCodeIdentifier": InstallLayout.label,
            "imageExtractor": binaries.appendingPathComponent("KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor").path,
            "networkHelper": binaries.appendingPathComponent("KoalaNet.app/Contents/MacOS/koala-net").path,
        ]
        // B01A2b: only when this version installed the broker.
        let broker = binaries.appendingPathComponent("KoalaBroker.app/Contents/MacOS/koala-broker")
        if FileManager.default.isExecutableFile(atPath: broker.path) { object["brokerHelper"] = broker.path }
        for key in ["logs", "audit", "maximumActiveConnections", "registryLeafSHA256"] {
            if let value = previous?[key] { object[key] = value }
        }
        if let registryLeafSHA256 { object["registryLeafSHA256"] = registryLeafSHA256 }
        object.merge(runtime) { _, new in new }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    func renderService(version: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "Label": InstallLayout.label,
            "ProgramArguments": [layout.version(version).appendingPathComponent("koala-manager").path,
                                 "--config", layout.managerConfiguration.path],
            "RunAtLoad": false, "KeepAlive": false, "AbandonProcessGroup": true,
            "ProcessType": "Interactive",
            "StandardErrorPath": layout.logs.appendingPathComponent("manager.log").path,
        ] as [String: Any], format: .xml, options: 0)
    }
#endif

    func logTail() -> String {
        guard let data = try? Data(contentsOf: layout.logs.appendingPathComponent("manager.log")) else {
            return "no manager log"
        }
        let lines = String(decoding: data.suffix(2_048), as: UTF8.self).split(separator: "\n").suffix(3)
        return "manager log: " + lines.joined(separator: " | ")
    }

    func prune(keep: [String]) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.versions.path) else { return }
        for name in names where !keep.contains(name) {
            try? FileManager.default.removeItem(at: layout.versions.appendingPathComponent(name))
        }
    }

    // MARK: State and files

    struct InstallState { let version: String; let runtimeReference: String; let runtime: [String: Any]? }

    func readInstallState() -> InstallState? {
        guard let data = try? InstallPayload.readRegularFile(layout.installState),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? String, let reference = object["runtimeReference"] as? String else {
            return nil
        }
        return InstallState(version: version, runtimeReference: reference, runtime: object["runtime"] as? [String: Any])
    }

    func writeInstallState(_ state: InstallState) throws {
        let object: [String: Any] = ["version": state.version, "runtimeReference": state.runtimeReference,
                                     "runtime": state.runtime ?? [:]]
        try writeAtomically(try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                            to: layout.installState, mode: 0o600)
    }

    func directory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else {
            throw InstallError("INSTALL_FAILED", "cannot create \(url.path): errno \(errno)")
        }
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid() else {
            throw InstallError("INSTALL_ROOT_UNSAFE", "\(url.path) is not a directory owned by you")
        }
    }

    /// A temporary sibling, fsynced, then renamed over the destination.
    func writeAtomically(_ data: Data, to url: URL, mode: mode_t) throws {
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        }
        let temporary = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.lowercased())")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard descriptor >= 0 else { throw InstallError("INSTALL_FAILED", "cannot write \(url.path): errno \(errno)") }
        var failed = fchmod(descriptor, mode) != 0
        data.withUnsafeBytes { buffer in
            var offset = 0
            while !failed && offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { failed = true } else { offset += written }
            }
        }
        failed = failed || fsync(descriptor) != 0
        close(descriptor)
        guard !failed, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw InstallError("INSTALL_FAILED", "cannot write \(url.path): errno \(errno)")
        }
    }
}
