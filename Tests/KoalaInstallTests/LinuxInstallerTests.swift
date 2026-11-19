// L06F2: install, upgrade, refusals and uninstall on Linux against scripted
// host tools: the systemd user unit, SHA-256-checked staging, the secret
// stores, and the readiness preflight.
#if os(Linux)
import Crypto
import Foundation
import KoalaSystem
import Testing
@testable import KoalaInstall

private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private final class Tools: InstallTools, @unchecked Sendable {
    var calls: [String] = []
    var active = false
    var cleared = 0
    var damage: String?
    func codesign(_ arguments: [String]) throws -> Data { Issue.record("codesign on Linux"); return Data() }
    func launchctl(_ arguments: [String]) -> (status: Int32, output: String) { Issue.record("launchctl on Linux"); return (1, "") }
    func systemctl(_ arguments: [String]) -> (status: Int32, output: String) {
        calls.append("systemctl " + arguments.joined(separator: " "))
        switch arguments.first {
        case "stop": active = false
        case "is-active": return (active ? 0 : 3, active ? "active" : "inactive")
        default: break
        }
        return (0, "")
    }
    func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        calls.append("pull")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    }
    func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        calls.append("import")
        return ["runtimeTrustKeys": trust.mapValues { $0.base64EncodedString() },
                "defaultRuntimeDigests": ["lean": "sha256:" + String(repeating: "b", count: 64)],
                "catalogDigests": [String: String](), "runtimeDigestsByFamily": [String: String]()]
    }
    func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String? { damage }
    func deleteKeychainItems() throws -> Int { calls.append("keyring"); return cleared }
}

/// Starts by reading the unit, as systemd would.
private final class Manager: ManagerControl, @unchecked Sendable {
    let unit: URL
    let tools: Tools
    var started: [String] = []
    var live: [String] = []
    init(unit: URL, tools: Tools) { self.unit = unit; self.tools = tools }
    func reachable() async -> Bool { tools.active }
    func liveVMs() async throws -> [String] { live }
    func start(timeoutSeconds: Int) async -> Bool {
        guard let text = try? String(contentsOf: unit, encoding: .utf8), let parsed = try? ManagerServiceUnit.parse(text) else {
            return false
        }
        started.append(URL(fileURLWithPath: parsed.executable).deletingLastPathComponent().lastPathComponent)
        tools.active = true
        return true
    }
    func stop(stopVMs: Bool) async -> ManagerStopOutcome { tools.active = false; return .stopped }
}

private struct Fixture {
    let home: URL
    let layout: InstallLayout
    let tools = Tools()
    var installer: Installer
    let manager: Manager

    init(readiness: [ReadinessCheck] = Fixture.ready(), freshAccount: Bool = false) throws {
        home = URL(fileURLWithPath: "/tmp/l06f2-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        layout = InstallLayout(root: home.appendingPathComponent("data/koala"),
                               plist: home.appendingPathComponent("config/systemd/user/\(ManagerServiceUnit.name)"),
                               runtimeRoot: home.appendingPathComponent("run/koala/run"), isDefaultRoot: true,
                               keyRoot: home.appendingPathComponent("config/koala"))
        // L06F3: a fresh account has no $XDG_DATA_HOME (~/.local/share) yet.
        if !freshAccount {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("data"), withIntermediateDirectories: true)
        }
        // $XDG_RUNTIME_DIR, which systemd creates at login.
        try FileManager.default.createDirectory(at: home.appendingPathComponent("run"), withIntermediateDirectories: true)
        manager = Manager(unit: layout.plist, tools: tools)
        installer = Installer(layout: layout, tools: tools, manager: manager)
        installer.readiness = { readiness }
    }

    static func ready(secretService: Bool = false) -> [ReadinessCheck] {
        ["user", "kernel", "landlock", "kvm", "cgroup", "psi", "session"].map { ReadinessCheck($0, .pass, "ok") }
            + [ReadinessCheck("secrets", .info, secretService ? HostReadiness.secretServiceDetail : "encrypted files")]
    }

    /// A Linux payload: plain executables and LICENSE, with install.json.
    func payload(_ version: String, broker: Bool = true, tamper: String? = nil,
                 tools: [String] = []) throws -> InstallPayload {
        let prefix = home.appendingPathComponent("payload-\(version)")
        var files: [String: String] = [:]
        for relative in InstallPayload.requiredFiles + (broker ? [InstallPayload.linuxBroker] : []) + tools {
            let url = prefix.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let body = Data("#!/bin/sh\n# \(relative) \(version)\n".utf8)
            try body.write(to: url)
            _ = chmod(url.path, 0o755)
            files[relative] = digest(body)
        }
        let manifest: [String: Any] = ["schemaVersion": 1, "version": version, "files": files,
                                       "runtime": ["reference": "ghcr.io/koala/runtime@sha256:" + String(repeating: "a", count: 64)],
                                       "trust": ["koala-release-2": Data(repeating: 7, count: 32).base64EncodedString()]]
        let manifestURL = prefix.appendingPathComponent(InstallPayload.manifestPath)
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys).write(to: manifestURL)
        let loaded = try InstallPayload.load(prefix: prefix)
        if let tamper { try Data("tampered".utf8).write(to: prefix.appendingPathComponent(tamper)) }
        return loaded
    }

    var configuration: [String: Any] {
        get throws { try JSONSerialization.jsonObject(with: Data(contentsOf: layout.managerConfiguration)) as? [String: Any] ?? [:] }
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
}

/// L06F3: found by the end-to-end install (test-l06f3.sh): a new user has no
/// ~/.local/share, and the install stopped with INSTALL_ROOT_UNSAFE.
@Test func aFreshAccountWithoutAnXDGDataDirectoryInstalls() async throws {
    let fixture = try Fixture(freshAccount: true); defer { fixture.remove() }
    let report = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(report.action == "installed")
    var info = stat()
    #expect(lstat(fixture.home.appendingPathComponent("data").path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    #expect(lstat(fixture.layout.root.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
}

@Test func aFreshInstallStagesWritesTheUnitAndStarts() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let report = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(report.action == "installed" && report.runtimePulled)
    #expect(fixture.tools.calls.first == "pull" && fixture.tools.calls.contains("import")
            && fixture.tools.calls.contains("systemctl daemon-reload"))
    let unit = try ManagerServiceUnit.parse(String(contentsOf: fixture.layout.plist, encoding: .utf8))
    let manager = fixture.layout.version("1.0.0").appendingPathComponent("koala-manager")
    #expect(unit.executable == manager.path && unit.configuration == fixture.layout.managerConfiguration.path)
    #expect(fixture.manager.started == ["1.0.0"])
    for name in ["koala-manager", "koala-net", "koala-image-extractor", "koala-broker"] {
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.layout.version("1.0.0").appendingPathComponent(name).path)
        #expect(attributes[.posixPermissions] as? Int == 0o700, "\(name)")
    }
    let configuration = try fixture.configuration
    #expect(configuration["workerCodeIdentifier"] as? String == "sha256:" + digest(try Data(contentsOf: manager)))
    #expect(configuration["networkHelper"] as? String == fixture.layout.version("1.0.0").appendingPathComponent("koala-net").path)
    #expect(configuration["brokerHelper"] as? String == fixture.layout.version("1.0.0").appendingPathComponent("koala-broker").path)
    let secrets = try #require(configuration["secrets"] as? [String: String])
    #expect(secrets == ["store": "files", "root": fixture.layout.root.appendingPathComponent("secrets").path,
                        "key": fixture.home.appendingPathComponent("config/koala/secret.key").path])
    #expect(configuration["brokerCredentials"] as? [String: String]
            == ["root": fixture.layout.root.appendingPathComponent("broker-secrets").path,
                "key": fixture.home.appendingPathComponent("config/koala/broker/secret.key").path])
    #expect(try FileManager.default.attributesOfItem(atPath: fixture.layout.managerConfiguration.path)[.posixPermissions] as? Int == 0o600)
}

/// L07G2: found by the whole-manager run (test-l07g2.sh): the worker looks for
/// cloud-hypervisor, virtiofsd and koala-confine beside the manager, and the
/// install did not stage them. A payload that lists all three gets them,
/// private; one that lists only some is refused.
@Test func thePayloadsVMProgramsAreStagedBesideTheManager() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    _ = try await fixture.installer.install(try fixture.payload("1.0.0", tools: InstallPayload.linuxHypervisorTools),
                                            stopVMs: false, registryLeafSHA256: nil)
    for name in ["cloud-hypervisor", "virtiofsd", "koala-confine"] {
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.layout.version("1.0.0").appendingPathComponent(name).path)
        #expect(attributes[.posixPermissions] as? Int == 0o700, "\(name)")
    }
    let partial = try fixture.payload("1.0.1", tools: [InstallPayload.linuxHypervisorTools[0]])
    await #expect(throws: InstallError.self) {
        _ = try await fixture.installer.install(partial, stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.version("1.0.1").path))
}

@Test func aKeyringIsChosenOnFirstInstallAndAChoiceIsKept() async throws {
    var fixture = try Fixture(readiness: Fixture.ready(secretService: true)); defer { fixture.remove() }
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(try fixture.configuration["secrets"] as? [String: String] == ["store": "secret-service"])
    // The keyring goes away: an upgrade keeps the store, so secrets don't seem to vanish.
    fixture.installer.readiness = { Fixture.ready(secretService: false) }
    _ = try await fixture.installer.install(try fixture.payload("1.1.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(try fixture.configuration["secrets"] as? [String: String] == ["store": "secret-service"])
}

@Test func anUpgradeStopsTheOldVersionAndPointsTheUnitAtTheNew() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    fixture.tools.calls.removeAll()
    let report = try await fixture.installer.install(try fixture.payload("1.1.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(report.action == "upgraded" && report.previousVersion == "1.0.0" && !report.runtimePulled)
    #expect(fixture.tools.calls.contains("systemctl stop koala-manager.service"))
    #expect(fixture.manager.started == ["1.0.0", "1.1.0"])
    #expect(try ManagerServiceUnit.parse(String(contentsOf: fixture.layout.plist, encoding: .utf8)).executable
            == fixture.layout.version("1.1.0").appendingPathComponent("koala-manager").path)
    // The same version again: unchanged, nothing restaged.
    #expect(try await fixture.installer.install(try fixture.payload("1.1.0"), stopVMs: false, registryLeafSHA256: nil).action == "unchanged")
}

// C36 (#398): the same version, with the installed runtime damaged: the
// manager stops, the runtime is pulled and imported again, and it starts.
private final class Said: @unchecked Sendable { var lines: [String] = [] }

@Test func aDamagedRuntimeIsPulledAgainWithTheSameVersion() async throws {
    var fixture = try Fixture(); defer { fixture.remove() }
    // C36A: what the repair says while it works, short enough to read.
    let said = Said()
    fixture.installer = Installer(layout: fixture.layout, tools: fixture.tools, manager: fixture.manager,
                                  progress: { said.lines.append($0) })
    fixture.installer.readiness = { Fixture.ready() }
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    fixture.tools.calls.removeAll()
    fixture.tools.damage = "runtime sha256:\(String(repeating: "b", count: 64)): corrupt"
    // C36A: with a VM running, the refusal says why and names the whole fix;
    // nothing is pulled or stopped.
    fixture.manager.live = ["dev"]
    await #expect(throws: InstallError("INSTALL_VMS_RUNNING", "the installed runtime is damaged and must be pulled "
        + "again, but VMs are running (dev); nothing was changed. Fix: koala system install --stop-vms")) {
        _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(!fixture.tools.calls.contains("pull") && fixture.tools.active)
    fixture.manager.live = []
    said.lines.removeAll()
    let report = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(report.action == "unchanged" && report.runtimePulled && report.runtimeRepaired)
    #expect(said.lines.first == "the installed runtime is damaged; pulling it again", "\(said.lines)")
    let calls = fixture.tools.calls
    #expect(calls.firstIndex(of: "pull")! < calls.firstIndex(of: "systemctl stop koala-manager.service")!)
    #expect(calls.firstIndex(of: "systemctl stop koala-manager.service")! < calls.firstIndex(of: "import")!)
    #expect(fixture.tools.active)
    fixture.tools.calls.removeAll(); fixture.tools.damage = nil
    let again = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    #expect(again.action == "unchanged" && !again.runtimePulled && !again.runtimeRepaired)
    #expect(!fixture.tools.calls.contains("pull") && !fixture.tools.calls.contains("import"))
}

@Test func refusalsChangeNothing() async throws {
    // A failed readiness check, with its fix.
    var fixture = try Fixture(readiness: [ReadinessCheck("kvm", .fail, "/dev/kvm is missing", fix: "sudo modprobe kvm_amd")])
    defer { fixture.remove() }
    await #expect(throws: InstallError("INSTALL_UNSUPPORTED_HOST", "kvm: /dev/kvm is missing; sudo modprobe kvm_amd")) {
        _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.root.path) && fixture.tools.calls.isEmpty)

    // A payload file that does not match install.json.
    fixture.installer.readiness = { Fixture.ready() }
    await #expect(throws: InstallError.self) {
        _ = try await fixture.installer.install(try fixture.payload("1.0.0", tamper: InstallPayload.manager),
                                                stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.plist.path))

    // A unit koala did not write.
    try FileManager.default.createDirectory(at: fixture.layout.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("[Service]\nExecStart=/bin/true\n".utf8).write(to: fixture.layout.plist)
    await #expect(throws: InstallError.self) {
        _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(try String(contentsOf: fixture.layout.plist, encoding: .utf8) == "[Service]\nExecStart=/bin/true\n")
}

@Test func aRootWithASpaceIsRefused() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    var spaced = fixture.installer
    spaced = Installer(layout: InstallLayout(root: fixture.home.appendingPathComponent("my data/koala"), plist: fixture.layout.plist,
                                             runtimeRoot: fixture.layout.runtimeRoot, isDefaultRoot: false, keyRoot: nil),
                       tools: fixture.tools, manager: fixture.manager)
    spaced.readiness = { Fixture.ready() }
    await #expect(throws: InstallError.self) {
        _ = try await spaced.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    }
}

@Test func uninstallKeepsDataAndPurgeRemovesDataKeysAndKeyringItems() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    let keys = fixture.home.appendingPathComponent("config/koala")
    try FileManager.default.createDirectory(at: keys, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 32).write(to: keys.appendingPathComponent("secret.key"))
    let report = try await fixture.installer.uninstall(stopVMs: false, purge: false, confirmed: false)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.plist.path))
    #expect(report.removed.contains(fixture.layout.versions.path) && report.retained.contains { $0.hasSuffix("/state") })
    #expect(FileManager.default.fileExists(atPath: keys.path), "keys stay with a plain uninstall")
    await #expect(throws: InstallError.self) { _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: false) }
    _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.root.path) && !FileManager.default.fileExists(atPath: keys.path))
    #expect(fixture.tools.calls.contains("keyring"))
}
// L21 (#509): rc.3 kept the CLI's templates and transfer state in the Mac's
// `~/Library/Application Support/Koala` on Linux. A default root's purge
// deletes Koala's entries there and the folders it leaves empty; nothing else.
private func plantLegacy(_ home: URL, extra: Bool) throws -> URL {
    let base = home.appendingPathComponent("Library/Application Support/Koala")
    for entry in ["templates/vm", "cli-transfers"] {
        try FileManager.default.createDirectory(at: base.appendingPathComponent(entry), withIntermediateDirectories: true)
    }
    try Data("{}".utf8).write(to: base.appendingPathComponent("templates/index.json"))
    if extra { try Data("mine".utf8).write(to: base.appendingPathComponent("../notes.txt").standardizedFileURL) }
    return base
}

@Test func purgeRemovesRc3sLegacyFolderAndOnlyKoalasEntries() async throws {
    var fixture = try Fixture(); defer { fixture.remove() }
    let base = try plantLegacy(fixture.home, extra: false)
    fixture.installer.legacyCLIRoot = base
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    var refusal: InstallError?
    do { _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: false) } catch let e as InstallError { refusal = e }
    #expect(refusal?.message.contains("rc.3's \(base.path) (templates, copy state)") == true, "the confirmation names it")
    let report = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("Library").path))
    #expect(report.removed.contains(base.appendingPathComponent("templates").path))
    #expect(report.removed.contains(fixture.home.appendingPathComponent("Library").path))
    #expect(FileManager.default.fileExists(atPath: fixture.home.path), "the home folder stays")
}

@Test func purgeKeepsWhatElseIsInTheLegacyFolders() async throws {
    var fixture = try Fixture(); defer { fixture.remove() }
    let base = try plantLegacy(fixture.home, extra: true)
    fixture.installer.legacyCLIRoot = base
    _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(!FileManager.default.fileExists(atPath: base.path), "Koala's folder is empty, so it goes")
    let notes = base.deletingLastPathComponent().appendingPathComponent("notes.txt")
    #expect(FileManager.default.fileExists(atPath: notes.path), "someone else's file stays, and its folder")
}

@Test func theLegacyFolderStaysWithAPlainUninstallOrWithoutALegacyRoot() async throws {
    var fixture = try Fixture(); defer { fixture.remove() }
    let base = try plantLegacy(fixture.home, extra: false)
    fixture.installer.legacyCLIRoot = base
    _ = try await fixture.installer.install(try fixture.payload("1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    _ = try await fixture.installer.uninstall(stopVMs: false, purge: false, confirmed: false)
    #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("templates/index.json").path))
    fixture.installer.legacyCLIRoot = nil
    _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("templates/index.json").path))
}

@Test func aLinkedLegacyFolderIsNotFollowed() async throws {
    var fixture = try Fixture(); defer { fixture.remove() }
    let elsewhere = fixture.home.appendingPathComponent("elsewhere")
    try FileManager.default.createDirectory(at: elsewhere.appendingPathComponent("templates"), withIntermediateDirectories: true)
    let parent = fixture.home.appendingPathComponent("Library/Application Support")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let base = parent.appendingPathComponent("Koala")
    try FileManager.default.createSymbolicLink(at: base, withDestinationURL: elsewhere)
    fixture.installer.legacyCLIRoot = base
    _ = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("templates").path))
}
#endif
