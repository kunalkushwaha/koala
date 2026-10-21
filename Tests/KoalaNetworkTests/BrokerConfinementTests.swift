// L04B4: the real koala-broker, started by the supervisor. Confined, it
// answers the first exchange and the supervisor's check accepts it; started
// unconfined, it refuses before serving its control socket and says why.
// L04B4_LEARN_SYSCALLS=1 runs the confined case with every syscall allowed
// (scripts/learn-broker-syscalls.sh).
#if os(Linux)
import Foundation
import KoalaSystem
import Testing
@_spi(Testing) @testable import KoalaNetwork

private func products(_ name: String) throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private struct BrokerRig {
    let root: URL
    let configuration: BrokerHostConfiguration
    init() throws {
        root = URL(fileURLWithPath: "/tmp/kbc-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("policies"),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        configuration = BrokerHostConfiguration(
            helper: try products("koala-broker"), policies: root.appendingPathComponent("policies").path,
            audit: root.appendingPathComponent("audit/audit.jsonl").path,
            diagnostics: root.appendingPathComponent("broker.log").path)
    }
    var diagnostics: String {
        (try? String(contentsOfFile: configuration.diagnostics, encoding: .utf8)) ?? ""
    }
}

@Suite(.serialized)
struct BrokerConfinementTests {
    @Test func theRealBrokerRunsConfinedAndTheSupervisorAcceptsIt() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let learning = ProcessInfo.processInfo.environment["L04B4_LEARN_SYSCALLS"] == "1"
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: true, spawnSyscalls: learning ? allSyscallNames() : nil)
        // Attaching starts the broker (the first exchange, then the check);
        // the attach itself, with no grants, is the broker's to refuse.
        _ = try? await supervisor.attach(vmID: "vm-l04b4", runID: "run-1", grants: [])
        let running = await supervisor.running, pid = await supervisor.pidForTesting
        #expect(running, "the broker did not start: \(rig.diagnostics)")
        #expect(isConfinedChild(pid: pid))
        #expect(!rig.diagnostics.contains("refused"), "\(rig.diagnostics)")
        await supervisor.stop()
    }

    @Test func theRealBrokerRefusesToRunUnconfined() async throws {
        let rig = try BrokerRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let supervisor = BrokerSupervisor(configuration: rig.configuration, verify: BrokerConfinement.verify,
                                          confineSpawn: false)
        await #expect(throws: BrokerHostError.self) {
            _ = try await supervisor.attach(vmID: "vm-l04b4", runID: "run-1", grants: [])
        }
        let running = await supervisor.running
        #expect(!running)
        #expect(rig.diagnostics.contains("refused: koala-broker is not confined"), "\(rig.diagnostics)")
    }
}
#endif
