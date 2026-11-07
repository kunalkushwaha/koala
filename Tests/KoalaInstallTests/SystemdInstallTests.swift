// L06F2: the real systemd user manager. Install a real payload (the built
// manager, helpers and koala-net) through real `systemctl --user`, start it,
// check it, and uninstall it. The runtime pull and import are scripted (they
// are L06F3). Run by scripts/test-l06f2.sh in a systemd container
// (KOALA_SYSTEMD_TEST=1, KOALA_PAYLOAD=PREFIX).
#if os(Linux)
import Foundation
import KoalaSystem
import Testing
@testable import KoalaInstall

private let payloadPrefix = ProcessInfo.processInfo.environment["KOALA_PAYLOAD"]

/// Real `systemctl --user`, scripted runtime.
private struct RealServiceTools: InstallTools {
    let real = SystemInstallTools()
    func codesign(_ arguments: [String]) throws -> Data { throw InstallError("TEST", "no codesign") }
    func launchctl(_ arguments: [String]) -> (status: Int32, output: String) { (1, "") }
    func systemctl(_ arguments: [String]) -> (status: Int32, output: String) { real.systemctl(arguments) }
    func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    }
    func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        ["runtimeTrustKeys": trust.mapValues { $0.base64EncodedString() }, "defaultRuntimeDigests": [String: String](),
         "catalogDigests": [String: String](), "runtimeDigestsByFamily": [String: String]()]
    }
    func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String? { nil }
    func deleteKeychainItems() throws -> Int { try real.deleteKeychainItems() }
}

/// The manager through systemd and its socket.
private struct RealManager: ManagerControl {
    let socket: String
    let tools: RealServiceTools
    func reachable() async -> Bool {
        let descriptor = Glibc.socket(AF_UNIX, LibC.streamSocket, 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in socket.utf8.prefix(buffer.count - 1).enumerated() { buffer[index] = byte }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }
    func liveVMs() async throws -> [String] { [] }
    func start(timeoutSeconds: Int) async -> Bool {
        guard tools.systemctl(["start", ManagerServiceUnit.name]).status == 0 else { return false }
        for _ in 0..<(timeoutSeconds * 4) {
            if await reachable() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }
    func stop(stopVMs: Bool) async -> ManagerStopOutcome {
        tools.systemctl(["stop", ManagerServiceUnit.name]).status == 0 ? .stopped : .failed("systemctl stop")
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_SYSTEMD_TEST"] == "1", "needs a systemd user manager"))
func aRealSystemdUserServiceInstallsRunsAndUninstalls() async throws {
    let payload = try InstallPayload.load(prefix: URL(fileURLWithPath: try #require(payloadPrefix)))
    let layout = InstallLayout.standard(root: nil)
    let tools = RealServiceTools()
    let runtime = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? ""
    let manager = RealManager(socket: runtime + "/koala/manager.sock", tools: tools)
    let installer = Installer(layout: layout, tools: tools, manager: manager) { print("progress: \($0)") }
    // The container's own readiness (no KVM) is not this test's subject.
    var host = installer
    host.readiness = { ["user", "kernel", "landlock", "kvm", "cgroup", "psi", "session"].map { ReadinessCheck($0, .pass, "ok") } }

    let report = try await host.install(payload, stopVMs: false, registryLeafSHA256: nil)
    print("REPORT \(report)")
    #expect(report.action == "installed")
    #expect(tools.systemctl(["is-active", ManagerServiceUnit.name]).output == "active")
    print("UNIT\n" + (try String(contentsOf: layout.plist, encoding: .utf8)))
    print("STATUS\n" + tools.systemctl(["status", "--no-pager", "--lines=0", ManagerServiceUnit.name]).output)
    let main = tools.systemctl(["show", "--property=MainPID", "--value", ManagerServiceUnit.name]).output
    let cgroup = (try? String(contentsOfFile: "/proc/\(main)/cgroup", encoding: .utf8)) ?? ""
    print("CGROUP pid \(main): \(cgroup.trimmingCharacters(in: .whitespacesAndNewlines))")
    #expect(cgroup.contains("/koala-manager.service"))
    #expect(await manager.reachable())

    // The service controller trusts what the installer wrote.
    let configuration = try JSONSerialization.jsonObject(with: Data(contentsOf: layout.managerConfiguration)) as? [String: Any]
    print("CONFIG secrets=\(configuration?["secrets"] ?? "-") worker=\(configuration?["workerCodeIdentifier"] ?? "-")")

    let removed = try await host.uninstall(stopVMs: false, purge: false, confirmed: false)
    print("UNINSTALL removed=\(removed.removed.count) retained=\(removed.retained.count)")
    #expect(!FileManager.default.fileExists(atPath: layout.plist.path))
    #expect(tools.systemctl(["is-active", ManagerServiceUnit.name]).output != "active")
    #expect(!(await manager.reachable()))
}
#endif
