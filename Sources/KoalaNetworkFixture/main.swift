import Darwin
import Foundation
@_spi(Testing) import KoalaNetwork

private struct SuiteReport: Codable {
    let schemaVersion: Int
    let activationBeforeTraffic: Bool
    let malformedFrameDenied: Bool
    let suspendResumeAcknowledged: Bool
    let aggregateQuotaRejected: Bool
    let unsupportedGrantRejected: Bool
    let staleHandleRejected: Bool
    let runReuseRejected: Bool
    let helperFailureContained: Bool
    let packetAuthorityRevoked: Bool
    let workerLossRevoked: Bool
    let protocolViolationRevoked: Bool
    let descriptorCanaryAbsent: Bool
    let reservationsReleased: Bool
    let firstPID: Int32
    let secondPID: Int32
    let finalSecond: NetworkSessionObservation
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.contains("--production") {
                try maliciousHelper(); return
            }
            guard arguments.count == 3, arguments[0] == "suite" else { usage() }
            let report = try await suite(
                helper: URL(fileURLWithPath: arguments[1]),
                work: URL(fileURLWithPath: arguments[2]))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report) + Data([0x0a]))
        } catch {
            FileHandle.standardError.write(Data("koala-network-fixture: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func activation(
        _ run: String, flows: Int = 2, pendingDials: Int = 1
    ) -> NetworkActivation {
        NetworkActivation(
            vmId: "vm-\(run)", runId: run, specGeneration: 1, routeRevision: 1,
            policyDigest: "sha256:" + String(repeating: "3", count: 64),
            guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
            gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
            prohibitedPrefixes: ["0.0.0.0/0"],
            grants: [NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 443)],
            aliases: [], quotas: NetworkQuotas(
                maxFlows: flows, maxPendingDials: pendingDials))
    }

    private static func suite(helper: URL, work: URL) async throws -> SuiteReport {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let diagnostics = work.appendingPathComponent("diagnostics")
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: diagnostics,
            limits: NetworkProviderLimits(
                maxSessions: 2, maxAggregateFlows: 4, maxAggregatePendingDials: 2,
                maxAggregateSocketBytes: 32 << 20, maxAggregateDescriptors: 10))

        let canary = work.appendingPathComponent("descriptor-canary")
        FileManager.default.createFile(atPath: canary.path, contents: Data("secret-canary".utf8))
        let canaryFD = open(canary.path, O_RDONLY | O_CLOEXEC)
        guard canaryFD >= 0 else { throw NetworkProviderError.system("open canary", errno) }
        defer { close(canaryFD) }

        let first = try await provider.openSession(activation("run-a"))
        let firstPacketFD = first.packetEndpoint.fileHandle.fileDescriptor
        let before = try await provider.observe(first.handle)
        let activationBeforeTraffic = before.phase == .opened && before.lastSequence == 0
        let firstActive = try await provider.activate(first.handle)
        guard firstActive.phase == .active else { throw NetworkProviderError.helperFailed("first activation") }

        var malformed = Data(repeating: 0, count: 34)
        malformed[12] = 0x08; malformed[13] = 0x00; malformed[14] = 0x45
        malformed[16] = 0; malformed[17] = 20
        try first.packetEndpoint.fileHandle.write(contentsOf: malformed)
        try await Task.sleep(for: .milliseconds(100))
        let afterFrame = try await provider.observe(first.handle)
        let malformedFrameDenied = afterFrame.denialEvents > 0

        let suspended = try await provider.suspendEgress(first.handle, reason: "fixture-route-change")
        let resumed = try await provider.resumeEgress(
            first.handle, routeRevision: 2, prohibitedPrefixes: ["0.0.0.0/0"],
            protectedPrefixes: [], hostPrefixes: [], policyDigest: activation("run-a").policyDigest)
        let suspendResumeAcknowledged = suspended.phase == .suspended
            && resumed.phase == .active && resumed.routeRevision == 2

        let second = try await provider.openSession(activation("run-b"))
        _ = try await provider.activate(second.handle)
        var sessionQuotaRejected = false
        do { _ = try await provider.openSession(activation("run-c")) }
        catch NetworkProviderError.resourceExhausted { sessionQuotaRejected = true }
        let flowQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("flow-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 1,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 10), activation: activation("run-flow"))
        let pendingQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("pending-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 1, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 10),
            activation: activation("run-pending", flows: 2, pendingDials: 2))
        let socketQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("socket-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 1,
                maxAggregateDescriptors: 10), activation: activation("run-socket"))
        let descriptorQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("descriptor-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 4), activation: activation("run-fd"))
        let aggregateQuotaRejected = sessionQuotaRejected && flowQuotaRejected
            && pendingQuotaRejected && socketQuotaRejected && descriptorQuotaRejected

        var unsupportedGrantRejected = false
        let unsupported = NetworkActivation(
            vmId: "vm-unsupported", runId: "run-unsupported", specGeneration: 1,
            routeRevision: 1, policyDigest: "sha256:" + String(repeating: "4", count: 64),
            guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
            gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
            prohibitedPrefixes: ["0.0.0.0/0"],
            grants: [NetworkGrant(protocolName: .tcp, address: "::1", port: 443)],
            aliases: [], quotas: NetworkQuotas(maxFlows: 1, maxPendingDials: 1))
        do { _ = try await provider.openSession(unsupported) }
        catch NetworkProviderError.invalidActivation { unsupportedGrantRejected = true }

        let lsof = try process("/usr/sbin/lsof", ["-p", "\(first.helperPID)"])
        let descriptorCanaryAbsent = !lsof.contains(canary.path)

        try await provider.killHelper(first.handle)
        var failedFirst = try await provider.observe(first.handle)
        for _ in 0..<100 where failedFirst.phase != .failed {
            try await Task.sleep(for: .milliseconds(10))
            failedFirst = try await provider.observe(first.handle)
        }
        let secondAfterKill = try await provider.observe(second.handle)
        let helperFailureContained = failedFirst.phase == .failed
            && secondAfterKill.phase == .active && secondAfterKill.helperAlive
        let packetAuthorityRevoked = fcntl(firstPacketFD, F_GETFD) == -1 && errno == EBADF

        try await provider.closeSession(first.handle)
        var staleHandleRejected = false
        do { _ = try await provider.observe(first.handle) }
        catch NetworkProviderError.staleHandle { staleHandleRejected = true }

        var runReuseRejected = false
        do { _ = try await provider.openSession(activation("run-a")) }
        catch NetworkProviderError.invalidActivation { runReuseRejected = true }

        try await provider.closeSession(second.handle)
        let loss = try await provider.openSession(activation("run-loss"))
        _ = try await provider.activate(loss.handle)
        try await provider.dropWorkerAuthority(loss.handle)
        var lossObservation = try await provider.observe(loss.handle)
        for _ in 0..<200 where lossObservation.phase != .failed {
            try await Task.sleep(for: .milliseconds(10))
            lossObservation = try await provider.observe(loss.handle)
        }
        let workerLossRevoked = lossObservation.phase == .failed
        try await provider.closeSession(loss.handle)
        let reservation = await provider.aggregateReservation()
        let maliciousProvider = try DedicatedNetworkSessionProvider(
            helper: URL(fileURLWithPath: CommandLine.arguments[0]),
            diagnosticsRoot: work.appendingPathComponent("malicious-diagnostics"),
            limits: NetworkProviderLimits(maxSessions: 1, maxAggregateFlows: 2,
                maxAggregatePendingDials: 1, maxAggregateSocketBytes: 16 << 20,
                maxAggregateDescriptors: 5))
        let malicious = try await maliciousProvider.openSession(activation("run-malicious"))
        let maliciousPacketFD = malicious.packetEndpoint.fileHandle.fileDescriptor
        var protocolViolationRevoked = false
        do { _ = try await maliciousProvider.activate(malicious.handle) }
        catch NetworkProviderError.protocolViolation {
            let observed = try await maliciousProvider.observe(malicious.handle)
            protocolViolationRevoked = observed.phase == .failed && !observed.helperAlive
                && fcntl(maliciousPacketFD, F_GETFD) == -1 && errno == EBADF
        }
        try await maliciousProvider.closeSession(malicious.handle)
        let finalSecond = secondAfterKill
        return SuiteReport(
            schemaVersion: 1, activationBeforeTraffic: activationBeforeTraffic,
            malformedFrameDenied: malformedFrameDenied,
            suspendResumeAcknowledged: suspendResumeAcknowledged,
            aggregateQuotaRejected: aggregateQuotaRejected,
            unsupportedGrantRejected: unsupportedGrantRejected,
            staleHandleRejected: staleHandleRejected, runReuseRejected: runReuseRejected,
            helperFailureContained: helperFailureContained,
            packetAuthorityRevoked: packetAuthorityRevoked,
            workerLossRevoked: workerLossRevoked,
            protocolViolationRevoked: protocolViolationRevoked,
            descriptorCanaryAbsent: descriptorCanaryAbsent,
            reservationsReleased: reservation == (0, 0, 0, 0),
            firstPID: first.helperPID, secondPID: second.helperPID, finalSecond: finalSecond)
    }

    private static func admissionRejected(
        helper: URL, root: URL, limits: NetworkProviderLimits,
        activation: NetworkActivation
    ) async throws -> Bool {
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: root, limits: limits)
        do { _ = try await provider.openSession(activation); return false }
        catch NetworkProviderError.resourceExhausted { return true }
    }

    private static func maliciousHelper() throws {
        var activation = Data(), byte: UInt8 = 0
        while Darwin.read(4, &byte, 1) == 1, byte != 0x0a {
            activation.append(byte)
            if activation.count > 1 << 20 { exit(2) }
        }
        let object = try JSONSerialization.jsonObject(with: activation) as? [String: Any]
        guard let runID = object?["runId"] as? String else { exit(2) }
        let event = Data("{\"schemaVersion\":1,\"runId\":\"\(runID)\",\"sequence\":1,\"kind\":\"ready\",\"routeRevision\":1.5}\n".utf8)
        try event.withUnsafeBytes { bytes in
            guard Darwin.write(4, bytes.baseAddress, bytes.count) == bytes.count else {
                throw NetworkProviderError.system("malicious event", errno)
            }
        }
        while true { pause() }
    }

    private static func process(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private static func usage() -> Never {
        FileHandle.standardError.write(Data("usage: koala-network-fixture suite HELPER WORK\n".utf8))
        exit(64)
    }
}
