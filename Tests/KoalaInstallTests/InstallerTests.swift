import Crypto
import KoalaSystem
import Foundation
@testable import KoalaInstall
import Testing

// R02A: install, upgrade, rollback and uninstall against scripted host tools.

private func scratch(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/r02a-\(tag)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private let workerEntitlements = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
"""
private let networkEntitlements = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>
"""

/// A payload prefix with every required file and a matching install.json.
private func makePayload(_ root: URL, version: String, reference: String = "registry.test/koala/runtime@sha256:"
                         + String(repeating: "a", count: 64)) throws -> InstallPayload {
    let prefix = root.appendingPathComponent("payload-\(version)")
    var files: [String: String] = [:]
    for relative in InstallPayload.requiredFiles {
        let url = prefix.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = relative == InstallPayload.networkEntitlements ? Data(networkEntitlements.utf8)
            : relative.hasSuffix(".entitlements") ? Data(workerEntitlements.utf8) : Data("\(relative) \(version)".utf8)
        try body.write(to: url)
        files[relative] = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }
    let manifest: [String: Any] = ["schemaVersion": 1, "version": version, "files": files,
                                   "runtime": ["reference": reference],
                                   "trust": ["test-key": Data(repeating: 7, count: 32).base64EncodedString()]]
    let url = prefix.appendingPathComponent(InstallPayload.manifestPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys).write(to: url)
    return try InstallPayload.load(prefix: prefix)
}

/// Records every call. `codesign --display` returns the entitlements last
/// signed into that path; `--verify` fails for paths in `brokenSignatures`.
private final class FakeTools: InstallTools, @unchecked Sendable {
    var calls: [String] = []
    var signed: [String: Data] = [:]
    var brokenSignatures: Set<String> = []
    var pulls = 0
    var failPull = false
    var damage: String?
    var keychainItems = 3
    var keychainFailures = 0
    var keychainSawRoot: [Bool] = []
    var root: URL?

    func codesign(_ arguments: [String]) throws -> Data {
        // A signature travels with the staged directory's rename.
        let path = arguments.last!.replacingOccurrences(of: ".partial/", with: "/")
        calls.append("codesign \(arguments.first!) \(URL(fileURLWithPath: path).lastPathComponent)")
        if arguments.first == "--force" {
            if let index = arguments.firstIndex(of: "--entitlements") {
                signed[path] = try Data(contentsOf: URL(fileURLWithPath: arguments[index + 1]))
            } else { signed[path] = Data() }
            return Data()
        }
        if arguments.first == "--verify" {
            guard signed[path] != nil, !brokenSignatures.contains(URL(fileURLWithPath: path).lastPathComponent) else {
                throw InstallError("INSTALL_SIGNING_FAILED", "invalid signature")
            }
            return Data()
        }
        return signed[path] ?? Data()
    }

    /// `print` after `bootout` reports the job gone after `unloadDelay`
    /// polls; `bootstrap` fails `bootstrapFailures` times first (EIO).
    var unloadDelay = 0
    var bootstrapFailures = 0
    private var pending = 0
    func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        switch arguments[0] {
        case "print":
            if pending > 0 { pending -= 1; return (0, "state = running") }
            return (113, "Could not find service")
        case "bootout": pending = unloadDelay
        case "bootstrap" where bootstrapFailures > 0:
            bootstrapFailures -= 1; calls.append("launchctl bootstrap-failed"); return (5, "Input/output error")
        default: break
        }
        calls.append("launchctl \(arguments[0])"); return (0, "")
    }

    func systemctl(_ arguments: [String]) -> (status: Int32, output: String) { (127, "not on macOS") }

    func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        pulls += 1; calls.append("pull \(pinnedLeafSHA256 ?? "-")")
        if failPull { throw InstallError("TEST", "registry down") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    }

    func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        calls.append("import")
        return ["runtimeTrustKeys": trust.mapValues { $0.base64EncodedString() },
                "defaultRuntimeDigests": ["lean": "sha256:" + String(repeating: "b", count: 64)],
                "catalogDigests": [String: String](), "runtimeDigestsByFamily": [String: String]()]
    }

    func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String? { damage }

    func deleteKeychainItems() throws -> Int {
        calls.append("keychain")
        keychainSawRoot.append(root.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        if keychainFailures > 0 {
            keychainFailures -= 1
            throw InstallError("INSTALL_FAILED", "cannot delete a keychain item for dev.koala.registry.v1: test")
        }
        return keychainItems
    }
}

/// A manager whose start succeeds unless the running plist names a version
/// in `failingVersions`.
private final class FakeManager: ManagerControl, @unchecked Sendable {
    let plist: URL
    var running = false
    var live: [String] = []
    var failingVersions: Set<String> = []
    var startedVersions: [String] = []
    var stops: [Bool] = []
    init(plist: URL) { self.plist = plist }

    func reachable() async -> Bool { running }
    func liveVMs() async throws -> [String] { live }
    func start(timeoutSeconds: Int) async -> Bool {
        guard let data = FileManager.default.contents(atPath: plist.path),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let manager = (object["ProgramArguments"] as? [String])?.first else { return false }
        let version = URL(fileURLWithPath: manager).deletingLastPathComponent().lastPathComponent
        startedVersions.append(version)
        running = !failingVersions.contains(version)
        return running
    }
    func stop(stopVMs: Bool) async -> ManagerStopOutcome {
        stops.append(stopVMs)
        if !live.isEmpty && !stopVMs { return .vmsRunning(live) }
        live = []; running = false; return .stopped
    }
}

private struct Fixture {
    let root: URL
    let layout: InstallLayout
    let tools = FakeTools()
    let manager: FakeManager
    var installer: Installer { Installer(layout: layout, tools: tools, manager: manager) }

    init(_ tag: String, defaultRoot: Bool = false) throws {
        root = try scratch(tag)
        layout = InstallLayout(root: root.appendingPathComponent("koala"),
                               plist: root.appendingPathComponent("LaunchAgents/dev.koala.manager.plist"),
                               runtimeRoot: root.appendingPathComponent("tmp/koala/rt"), isDefaultRoot: defaultRoot)
        manager = FakeManager(plist: layout.plist)
        // The per-user temporary directory always exists on a real host.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: false)
    }

    func configuration() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: layout.managerConfiguration)) as! [String: Any]
    }
    func plistArguments() throws -> [String] {
        let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: layout.plist), format: nil)
        return (object as! [String: Any])["ProgramArguments"] as! [String]
    }
    func mode(_ url: URL) -> mode_t { var status = stat(); lstat(url.path, &status); return status.st_mode & 0o7777 }
}

@Test func payloadIsFoundThroughASymlinkAndChecked() throws {
    let root = try scratch("payload"); defer { try? FileManager.default.removeItem(at: root) }
    let payload = try makePayload(root, version: "1.0.0")
    let link = root.appendingPathComponent("brew-bin-koala")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: payload.url("bin/koala"))
    #expect(InstallPayload.prefix(ofExecutable: link.path)?.resolvingSymlinksInPath().path
            == payload.prefix.resolvingSymlinksInPath().path)
    #expect(InstallPayload.prefix(ofExecutable: root.appendingPathComponent("nowhere").path) == nil)
    try payload.verify()

    try Data("altered".utf8).write(to: payload.url(InstallPayload.manager))
    #expect(throws: InstallError.self, "an altered file is refused") { try payload.verify() }
}

@Test func manifestRefusesUnsafeFields() throws {
    let good: [String: Any] = ["schemaVersion": 1, "version": "1.0.0", "files": ["bin/koala": String(repeating: "0", count: 64)],
                               "runtime": ["reference": "ghcr.io/x/y@sha256:" + String(repeating: "c", count: 64)],
                               "trust": ["k": Data(repeating: 1, count: 32).base64EncodedString()]]
    _ = try InstallManifest.parse(JSONSerialization.data(withJSONObject: good))
    for (key, value) in [("version", "../evil" as Any), ("version", ".hidden"),
                         ("files", ["../bin/koala": String(repeating: "0", count: 64)]),
                         ("files", ["/bin/koala": String(repeating: "0", count: 64)]),
                         ("runtime", ["reference": "ghcr.io/x/y:latest"]),
                         ("trust", ["k": "c2hvcnQ="]), ("extra", 1)] {
        var bad = good; bad[key] = value
        #expect(throws: InstallError.self, "\(key) = \(value)") {
            try InstallManifest.parse(JSONSerialization.data(withJSONObject: bad))
        }
    }
}

// L01C3: the launchd installer flow (macOS-only; the systemd installer is L06).
#if canImport(Darwin)
@Test func freshInstallStagesSignsAndStarts() async throws {
    let fixture = try Fixture("fresh"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    let payload = try makePayload(fixture.root, version: "1.0.0")
    let report = try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: "ab")
    #expect(report == InstallReport(version: "1.0.0", previousVersion: nil, action: "installed", runtimePulled: true))

    let binaries = fixture.layout.version("1.0.0")
    #expect(try fixture.plistArguments() == [binaries.appendingPathComponent("koala-manager").path, "--config",
                                             fixture.layout.managerConfiguration.path])
    #expect(fixture.mode(fixture.layout.plist) == 0o644)
    #expect(fixture.mode(fixture.layout.managerConfiguration) == 0o600)
    #expect(fixture.mode(fixture.layout.root) == 0o700)
    let configuration = try fixture.configuration()
    #expect(configuration["networkHelper"] as? String
            == binaries.appendingPathComponent("KoalaNet.app/Contents/MacOS/koala-net").path)
    #expect(configuration["runtimeRoot"] as? String == fixture.layout.runtimeRoot.path)
    #expect(configuration["registryLeafSHA256"] as? String == "ab")
    #expect((configuration["defaultRuntimeDigests"] as? [String: String])?["lean"] != nil)
    // Signed with identifiers and entitlements, then verified, before launchd sees it.
    #expect(fixture.tools.calls.filter { $0.hasPrefix("codesign --force") }.count == 3)
    #expect(fixture.tools.signed[binaries.appendingPathComponent("koala-manager").path] == Data(workerEntitlements.utf8))
    // C06A: the network helper is a bundle signed with the payload's entitlements.
    #expect(fixture.tools.signed[binaries.appendingPathComponent("KoalaNet.app").path]
            == Data(networkEntitlements.utf8))
    let order = fixture.tools.calls
    #expect(order.firstIndex(of: "pull ab")! < order.firstIndex(of: "import")!)
    #expect(order.firstIndex(of: "import")! < order.firstIndex(of: "launchctl bootstrap")!)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.downloads.path + "/x"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.layout.downloads.path).isEmpty)

    // Installing the same payload again changes nothing and pulls nothing.
    let again = try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: "ab")
    #expect(again.action == "unchanged" && !again.runtimePulled && fixture.tools.pulls == 1)
    #expect(fixture.tools.calls.filter { $0.hasPrefix("codesign --force") }.count == 3, "nothing was re-signed")
    #expect(fixture.manager.stops.isEmpty, "the running manager was left alone")
}

// C36 (#398): the same release again, with the installed runtime damaged: the
// runtime is pulled and imported again (with --stop-vms when VMs run), and
// the report says so.
@Test func aDamagedRuntimeIsPulledAgainBySystemInstall() async throws {
    let fixture = try Fixture("damaged"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    let payload = try makePayload(fixture.root, version: "1.0.0")
    _ = try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil)
    fixture.tools.damage = "runtime sha256:\(String(repeating: "b", count: 64)): corrupt"
    fixture.manager.live = ["dev"]
    // C36A: the refusal says why the same version must stop VMs.
    await #expect(throws: InstallError("INSTALL_VMS_RUNNING", "the installed runtime is damaged and must be pulled "
        + "again, but VMs are running (dev); nothing was changed. Fix: koala system install --stop-vms")) {
        try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(fixture.tools.pulls == 1, "a refusal pulls nothing")
    let report = try await fixture.installer.install(payload, stopVMs: true, registryLeafSHA256: nil)
    #expect(report == InstallReport(version: "1.0.0", previousVersion: "1.0.0", action: "unchanged",
                                    runtimePulled: true, runtimeRepaired: true))
    #expect(fixture.tools.pulls == 2 && fixture.tools.calls.filter { $0 == "import" }.count == 2)
    #expect(fixture.manager.stops == [true] && fixture.manager.running)
    // Whole again: the next install changes nothing.
    fixture.tools.damage = nil
    let again = try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil)
    #expect(again.action == "unchanged" && !again.runtimePulled && !again.runtimeRepaired && fixture.tools.pulls == 2)
}

@Test func upgradeDrainsOnlyWithStopVMsAndKeepsUserSettings() async throws {
    let fixture = try Fixture("upgrade"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    let first = try makePayload(fixture.root, version: "1.0.0")
    _ = try await fixture.installer.install(first, stopVMs: false, registryLeafSHA256: nil)
    var configuration = try fixture.configuration()
    configuration["logs"] = ["perRunMiB": 8, "totalMiB": 64, "completedRetentionHours": 24]
    configuration["audit"] = ["retentionDays": 90]
    configuration["maximumActiveConnections"] = 7
    try JSONSerialization.data(withJSONObject: configuration).write(to: fixture.layout.managerConfiguration)

    fixture.manager.live = ["dev"]
    let second = try makePayload(fixture.root, version: "2.0.0",
                                 reference: "registry.test/koala/runtime@sha256:" + String(repeating: "d", count: 64))
    await #expect(throws: InstallError("INSTALL_VMS_RUNNING", "VMs are running (dev); use --stop-vms to stop them")) {
        try await fixture.installer.install(second, stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(try fixture.plistArguments()[0].contains("/1.0.0/"), "the old version still serves")
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.version("2.0.0").path))

    let report = try await fixture.installer.install(second, stopVMs: true, registryLeafSHA256: nil)
    #expect(report == InstallReport(version: "2.0.0", previousVersion: "1.0.0", action: "upgraded", runtimePulled: true))
    #expect(fixture.manager.stops == [true])
    configuration = try fixture.configuration()
    #expect(configuration["maximumActiveConnections"] as? Int == 7)
    #expect((configuration["logs"] as? [String: Int])?["totalMiB"] == 64)
    #expect((configuration["audit"] as? [String: Int])?["retentionDays"] == 90)
    // The previous version is kept for rollback; older ones are pruned.
    #expect(FileManager.default.fileExists(atPath: fixture.layout.version("1.0.0").path))
    _ = try await fixture.installer.install(try makePayload(fixture.root, version: "3.0.0"), stopVMs: true,
                                            registryLeafSHA256: nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.layout.versions.path).sorted() == ["2.0.0", "3.0.0"])
}

@Test func upgradeWaitsForLaunchdAndRetriesBootstrap() async throws {
    let fixture = try Fixture("launchd"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.installer.install(try makePayload(fixture.root, version: "1.0.0"), stopVMs: false,
                                            registryLeafSHA256: nil)
    fixture.tools.unloadDelay = 3; fixture.tools.bootstrapFailures = 2
    let report = try await fixture.installer.install(try makePayload(fixture.root, version: "2.0.0"), stopVMs: true,
                                                     registryLeafSHA256: nil)
    #expect(report.action == "upgraded")
    #expect(fixture.tools.calls.filter { $0 == "launchctl bootstrap-failed" }.count == 2)
    #expect(try fixture.plistArguments()[0].contains("/2.0.0/") && fixture.manager.running)
}

@Test func aVersionThatWillNotStartRollsBack() async throws {
    let fixture = try Fixture("rollback"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.installer.install(try makePayload(fixture.root, version: "2.0.0"), stopVMs: false,
                                            registryLeafSHA256: nil)
    let before = try Data(contentsOf: fixture.layout.managerConfiguration)
    // A downgrade over a newer state schema: the older manager exits at startup.
    fixture.manager.failingVersions = ["1.0.0"]
    await #expect(throws: InstallError.self) {
        try await fixture.installer.install(try makePayload(fixture.root, version: "1.0.0"), stopVMs: false,
                                            registryLeafSHA256: nil)
    }
    #expect(fixture.manager.startedVersions.suffix(2) == ["1.0.0", "2.0.0"], "the new one failed, the old one restarted")
    #expect(fixture.manager.running)
    #expect(try fixture.plistArguments()[0].contains("/2.0.0/"))
    #expect(try Data(contentsOf: fixture.layout.managerConfiguration) == before)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.version("1.0.0").path))
}

@Test func refusalsChangeNothing() async throws {
    let fixture = try Fixture("refuse"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    let payload = try makePayload(fixture.root, version: "1.0.0")

    // A plist that this layout does not own.
    try FileManager.default.createDirectory(at: fixture.layout.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
    let foreign = try PropertyListSerialization.data(fromPropertyList: [
        "Label": "dev.koala.manager", "ProgramArguments": ["/elsewhere/koala-manager", "--config", "/elsewhere/m.json"],
    ], format: .xml, options: 0)
    try foreign.write(to: fixture.layout.plist)
    await #expect(throws: InstallError.self) { try await fixture.installer.install(payload, stopVMs: true, registryLeafSHA256: nil) }
    #expect(try Data(contentsOf: fixture.layout.plist) == foreign)
    await #expect(throws: InstallError.self) { try await fixture.installer.uninstall(stopVMs: true, purge: false, confirmed: false) }
    #expect(FileManager.default.fileExists(atPath: fixture.layout.plist.path))
    try FileManager.default.removeItem(at: fixture.layout.plist)

    // A root that others can read.
    try FileManager.default.createDirectory(at: fixture.layout.root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    await #expect(throws: InstallError.self) { try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil) }
    chmod(fixture.layout.root.path, 0o700)

    // A signature that does not verify after re-signing.
    fixture.tools.brokenSignatures = ["KoalaNet.app"]
    await #expect(throws: InstallError.self) { try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil) }
    fixture.tools.brokenSignatures = []
    // A runtime that cannot be pulled.
    fixture.tools.failPull = true
    await #expect(throws: InstallError.self) { try await fixture.installer.install(payload, stopVMs: false, registryLeafSHA256: nil) }

    #expect(!FileManager.default.fileExists(atPath: fixture.layout.plist.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.managerConfiguration.path))
    #expect(!fixture.tools.calls.contains("launchctl bootstrap"))
    #expect((try? FileManager.default.contentsOfDirectory(atPath: fixture.layout.versions.path)) ?? [] == [])
}

@Test func uninstallKeepsDataAndPurgeNeedsConfirmation() async throws {
    let fixture = try Fixture("uninstall"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.installer.install(try makePayload(fixture.root, version: "1.0.0"), stopVMs: false,
                                            registryLeafSHA256: nil)
    let volume = fixture.layout.root.appendingPathComponent("storage/volume.ext4")
    try Data("data".utf8).write(to: volume)

    fixture.manager.live = ["dev"]
    await #expect(throws: InstallError("INSTALL_VMS_RUNNING", "VMs are running (dev); use --stop-vms to stop them")) {
        try await fixture.installer.uninstall(stopVMs: false, purge: false, confirmed: false)
    }
    #expect(FileManager.default.fileExists(atPath: fixture.layout.plist.path))

    let report = try await fixture.installer.uninstall(stopVMs: true, purge: false, confirmed: false)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.plist.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.versions.path))
    #expect(FileManager.default.fileExists(atPath: volume.path), "volumes are kept")
    #expect(report.retained.contains(fixture.layout.root.appendingPathComponent("storage").path))
    #expect(report.keychainItemsDeleted == nil && !fixture.tools.calls.contains("keychain"))

    await #expect(throws: InstallError.self) { try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: false) }
    #expect(FileManager.default.fileExists(atPath: volume.path))
    let purged = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.root.path))
    #expect(purged.keychainItemsDeleted == nil && purged.note != nil, "a non-default root leaves the keychain alone")
    #expect(!fixture.tools.calls.contains("keychain"))
}

@Test func runtimeRootMustFitSocketPaths() async throws {
    let fixture = try Fixture("sockets"); defer { try? FileManager.default.removeItem(at: fixture.root) }
    let long = InstallLayout(root: fixture.layout.root, plist: fixture.layout.plist,
                             runtimeRoot: fixture.root.appendingPathComponent(String(repeating: "r", count: 60)),
                             isDefaultRoot: false)
    await #expect(throws: InstallError.self) {
        try await Installer(layout: long, tools: fixture.tools, manager: fixture.manager)
            .install(try makePayload(fixture.root, version: "1.0.0"), stopVMs: false, registryLeafSHA256: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.root.path))
    // The standard layout fits for this user.
    #expect(InstallLayout.standard(root: nil).longestSocketPath <= InstallLayout.socketPathLimit)
    #expect(InstallLayout.standard(root: nil).runtimeRoot.path.hasSuffix("/.koala/run"))
}

@Test func purgeOfTheDefaultRootDeletesKeychainItems() async throws {
    let fixture = try Fixture("purge", defaultRoot: true); defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.createDirectory(at: fixture.layout.root, withIntermediateDirectories: false)
    let report = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(report.keychainItemsDeleted == 3)
}

@Test func aKeychainFailureKeepsTheDataRootSoThePurgeCanBeRepeated() async throws {
    let fixture = try Fixture("purge-retry", defaultRoot: true); defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.createDirectory(at: fixture.layout.root, withIntermediateDirectories: false)
    let volume = fixture.layout.root.appendingPathComponent("storage/volume.ext4")
    try FileManager.default.createDirectory(at: volume.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("v".utf8).write(to: volume)
    fixture.tools.root = fixture.layout.root
    fixture.tools.keychainFailures = 1

    await #expect(throws: InstallError("INSTALL_FAILED", "cannot delete a keychain item for dev.koala.registry.v1: test")) {
        try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    }
    #expect(FileManager.default.fileExists(atPath: volume.path), "the data root survives a keychain failure")

    let report = try await fixture.installer.uninstall(stopVMs: false, purge: true, confirmed: true)
    #expect(report.keychainItemsDeleted == 3)
    #expect(!FileManager.default.fileExists(atPath: fixture.layout.root.path))
    #expect(fixture.tools.keychainSawRoot == [true, true], "the keychain is purged before the data root")
}

// L10G2 (L10): a purge deletes the broker's API keys too. Run on a temporary
// file keychain, never the login keychain.
@Test(.serialized) func aPurgeDeletesKoalasThreeKeychainServicesAndNothingElse() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("l10g2-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keychain = directory.appendingPathComponent("t.keychain-db").path
    func security(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #expect(try security(["create-keychain", "-p", "l10g2", keychain]) == 0)
    defer { _ = try? security(["delete-keychain", keychain]) }
    #expect(try security(["unlock-keychain", "-p", "l10g2", keychain]) == 0)
    let koala = ["dev.koala.registry.v1", "dev.koala.guest-secret.v1", "dev.koala.broker-credential.v1"]
    for service in koala + ["dev.example.other"] {
        #expect(try security(["add-generic-password", "-s", service, "-a", "canary", "-w", "canary-value", keychain]) == 0)
    }
    #expect(try SystemInstallTools().deleteKeychainItems(keychain: keychain) == 3)
    for service in koala {
        #expect(try security(["find-generic-password", "-s", service, "-a", "canary", keychain]) == 44, "\(service) is gone")
    }
    #expect(try security(["find-generic-password", "-s", "dev.example.other", "-a", "canary", keychain]) == 0,
            "another program's item is kept")
}
#endif
