import Crypto
import KoalaSystem
import Foundation
#if canImport(Darwin)
import KoalaSandboxSupport
#endif
import KoalaWorker
import KoalaCore

public enum ProductionWorkerProcess {
    /// A production worker runs only inside the exact per-run profile its
    /// bootstrap names: the process must be sandboxed and the profile file
    /// must hash to the bootstrap digest.
    static func verifySandbox(bootstrap: WorkerBootstrap, layout: RuntimeLayout) throws {
        #if !canImport(Darwin)
        // L07C: the per-run Landlock and seccomp profile the manager applied:
        // the host's mechanism, the profile the bootstrap names, and the
        // confinement itself (the runtime root is a directory it must be
        // refused).
        guard bootstrap.sandbox.mechanism == HostPlatform.workerMechanism else {
            throw RuntimeProcessError.invalidConfiguration("worker is not sandboxed: mechanism")
        }
        let profile = try RuntimeFiles.read(layout.sandboxProfile, limit: 1 << 20)
        let digest = SHA256.hash(data: profile).map { String(format: "%02x", $0) }.joined()
        guard digest == bootstrap.sandbox.profileSHA256 else {
            throw RuntimeProcessError.invalidConfiguration("sandbox profile digest")
        }
        do { try verifyConfined(probe: layout.root.path) } catch {
            throw RuntimeProcessError.invalidConfiguration("worker is not sandboxed: \(error)")
        }
        #else
        guard bootstrap.sandbox.mechanism == HostPlatform.workerMechanism,
              koala_sandbox_is_sandboxed(getpid()) == 1 else {
            throw RuntimeProcessError.invalidConfiguration("worker is not sandboxed")
        }
        let profile = try RuntimeFiles.read(layout.sandboxProfile, limit: 1 << 20)
        let digest = SHA256.hash(data: profile).map { String(format: "%02x", $0) }.joined()
        guard digest == bootstrap.sandbox.profileSHA256 else {
            throw RuntimeProcessError.invalidConfiguration("sandbox profile digest")
        }
        #endif
    }

    public static func run(runDirectory: URL) async throws {
        let layout = try RuntimeLayout(
            root: runDirectory.deletingLastPathComponent(),
            runID: runDirectory.lastPathComponent)
        try RuntimeFiles.ensureExistingRun(layout)
        try validateInheritedDescriptors()
        let bootstrap: WorkerBootstrap = try decodeDescriptor(3, limit: 1 << 20)
        let plan = try RuntimeFiles.decode(
            WorkerLaunchPlan.self, from: layout.plan, limit: 1 << 20)
        let secret = try readDescriptor(4, limit: 128)
        guard bootstrap.runId == layout.runID,
              bootstrap.descriptors["bootstrap-manifest"] == 3,
              bootstrap.descriptors["auth-secret"] == 4,
              bootstrap.descriptors["serial-output"] == 5,
              bootstrap.descriptors["event-output"] == 6,
              bootstrap.descriptors["control-listener"] == 7,
              bootstrap.descriptors["disk-lease"] == 8,
              bootstrap.descriptors["execution-listener"] == 9,
              bootstrap.descriptors["stream-listener"] == 10,
              bootstrap.descriptors["secret-input"].map({ $0 == 11 }) ?? true,
              bootstrap.descriptors["network-packet"].map({ $0 == 12 }) ?? true,
              Set(bootstrap.descriptors.keys).subtracting([
                  "bootstrap-manifest", "auth-secret", "serial-output", "event-output",
                  "control-listener", "disk-lease", "execution-listener", "stream-listener",
                  "secret-input", "network-packet",
              ]).isEmpty,
              secret.count == 32 else {
            throw RuntimeProcessError.invalidConfiguration("inherited worker identity")
        }
        guard flock(8, LOCK_EX | LOCK_NB) == 0 else {
            throw RuntimeProcessError.process("inherited disk lease unavailable")
        }
        try verifySandbox(bootstrap: bootstrap, layout: layout)
        FaultPoints.hit("worker.lease-held")  // S04A2A: before the VM exists
        #if os(Linux)
        // L07D: Cloud Hypervisor, with the pinned tools the plan names.
        guard let tools = plan.hypervisorTools else {
            throw RuntimeProcessError.invalidConfiguration("the plan names no hypervisor")
        }
        let backend = ContainerizationBackend(
            machine: try CHWorkerMachine(tools: tools, runDirectory: layout.directory,
                                         hypervisorDirectory: layout.hypervisorDirectory))
        #else
        let backend = defaultVirtualMachineBackend()
        #endif
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan, journalURL: layout.journal,
            inheritedJournalDescriptor: 6, inheritedSerialDescriptor: 5, backend: backend)
        let authenticator = try ReconnectAuthenticator(
            secret: secret, runID: bootstrap.runId)
        let endpoint = WorkerControlEndpoint(worker: worker, authenticator: authenticator)
        let server = try WorkerControlServer(inheritedListener: 7, endpoint: endpoint)
        let executionEndpoint = WorkerExecutionEndpoint(
            runID: bootstrap.runId, workerInstanceID: bootstrap.workerInstanceId,
            engine: worker.executionEngine, authenticator: authenticator)
        let executionServer = try WorkerExecutionServer(
            inheritedListener: 9, endpoint: executionEndpoint)
        let streamEndpoint = WorkerStreamEndpoint(
            runID: bootstrap.runId, workerInstanceID: bootstrap.workerInstanceId,
            authenticator: authenticator, hub: worker.streamHub)
        let transferEndpoint = worker.transferBackend.map {
            WorkerTransferEndpoint(
                runID: bootstrap.runId, workerInstanceID: bootstrap.workerInstanceId,
                authenticator: authenticator, backend: $0)
        }
        let streamServer = try WorkerStreamServer(
            inheritedListener: 10, endpoint: streamEndpoint, hub: worker.streamHub,
            transfers: transferEndpoint)
        let completion = WorkerProcessCompletion()
        #if canImport(Darwin)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Koala VM \(bootstrap.vmId)")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            _ = flock(8, LOCK_UN)
        }
        #else
        // L01C2: the Linux power assertion (a logind inhibitor) is L06.
        defer { _ = flock(8, LOCK_UN) }
        #endif
        let term = installSignalSource(SIGTERM) { Task { await completion.resolve(.signal) } }
        let interrupt = installSignalSource(SIGINT) { Task { await completion.resolve(.signal) } }
        defer { term.cancel(); interrupt.cancel() }

        Task {
            do {
                while true {
                    do {
                        try await server.serveOne()
                    } catch is WorkerError {
                        // A malformed, unauthenticated, replayed or phase-invalid
                        // request must not grant a same-UID client a VM kill switch.
                        continue
                    }
                    if await worker.observation().phase == .stopped {
                        await completion.resolve(.stopped)
                        return
                    }
                }
            } catch {
                await completion.resolve(.controlFailure)
            }
        }
        Task {
            while true {
                do { try await executionServer.serveOne() }
                catch is WorkerError {
                    // Reject malformed, unauthenticated, replayed and
                    // authority-expanding execution requests without changing
                    // lifecycle ownership.
                    continue
                }
                catch { return }
            }
        }
        Task {
            while true {
                do { try await streamServer.serveOne() }
                catch is WorkerError { continue }
                catch is ExecutionStreamFailure { continue }
                catch { return }
            }
        }
        // Secret values arrive only on the anonymous `secret-input` pipe,
        // read before boot and never written anywhere.
        var secrets: GuestSecretMaterial?
        if bootstrap.descriptors["secret-input"] != nil {
            do {
                secrets = try GuestSecretInput.read(expected: GuestSecretBinding(
                    vmID: bootstrap.vmId, runID: bootstrap.runId,
                    specGeneration: bootstrap.specGeneration))
            } catch {
                // A fixed code: the error never reaches the journal.
                await worker.failBeforeBoot(code: "SECRET_INPUT_INVALID")
                await awaitObservedFailure(completion)
                throw RuntimeProcessError.invalidConfiguration("secret input")
            }
        }
        // S01B2A: the packet endpoint of the manager-owned session. The
        // worker only attaches it to the VM; it holds no network authority.
        var network: WorkerNetworkAttachment?
        if bootstrap.descriptors["network-packet"] != nil {
            var socketType: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: socketType))
            guard getsockopt(12, SOL_SOCKET, SO_TYPE, &socketType, &length) == 0,
                  socketType == LibC.datagramSocket else {
                await worker.failBeforeBoot(code: "NETWORK_PACKET_INVALID")
                await awaitObservedFailure(completion)
                throw RuntimeProcessError.invalidConfiguration("network packet descriptor")
            }
            network = WorkerNetworkAttachment(
                fileHandle: FileHandle(fileDescriptor: 12, closeOnDealloc: true), activated: true)
        }
        do { _ = try await worker.start(network: network, secrets: secrets) }
        catch {
            await awaitObservedFailure(completion)
            throw error
        }
        let watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                #if os(Linux)
                // L07G3: Cloud Hypervisor is its own process; if it dies, nothing
                // else tells the worker (VZ's machine reports its own stop).
                if await worker.checkMachineExited() { await completion.resolve(.machineExited); return }
                #endif
                // C15: an execution whose result the guest couldn't record.
                if await worker.checkUnrecordedResult() { await completion.resolve(.resultUnrecorded); return }
            }
        }
        defer { watchdog.cancel() }
        switch await completion.wait() {
        case .signal, .controlFailure:
            _ = await worker.stop(force: false)
        case .stopped, .bootFailure:
            break
        case .machineExited:
            throw RuntimeProcessError.process("the virtual machine exited on its own")
        case .resultUnrecorded:
            throw RuntimeProcessError.process(
                "an execution's result could not be recorded in the guest (its disk full or damaged); the VM was stopped")
        }
    }

    /// After a failed start, stays reachable until the manager's status poll
    /// has observed the stopped phase (the control loop then resolves), so
    /// the start is recorded as a confirmed boot failure; bounded at 10 s.
    private static func awaitObservedFailure(_ completion: WorkerProcessCompletion) async {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            await completion.resolve(.bootFailure)
        }
        _ = await completion.wait()
        timeout.cancel()
    }

    private enum Completion: Sendable { case signal, stopped, controlFailure, bootFailure, machineExited, resultUnrecorded }

    private actor WorkerProcessCompletion {
        private var value: Completion?
        private var continuation: CheckedContinuation<Completion, Never>?

        func wait() async -> Completion {
            if let value { return value }
            return await withCheckedContinuation { continuation = $0 }
        }

        func resolve(_ result: Completion) {
            guard value == nil else { return }
            value = result
            continuation?.resume(returning: result)
            continuation = nil
        }
    }

    private static func validateInheritedDescriptors() throws {
        for descriptor: Int32 in [3, 4, 5, 6, 8] {
            var info = stat()
            guard fstat(descriptor, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw RuntimeProcessError.invalidConfiguration(
                    "unsafe inherited descriptor \(descriptor)")
            }
        }
        for descriptor: Int32 in [7, 9, 10] {
            var socketType: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: socketType))
            guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &socketType, &length) == 0,
                  socketType == LibC.streamSocket else {
                throw RuntimeProcessError.invalidConfiguration(
                    "worker listener descriptor \(descriptor)")
            }
        }
    }

    private static func decodeDescriptor<T: Decodable>(
        _ descriptor: Int32, limit: Int
    ) throws -> T {
        try JSONDecoder().decode(T.self, from: readDescriptor(descriptor, limit: limit))
    }

    private static func readDescriptor(_ descriptor: Int32, limit: Int) throws -> Data {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw RuntimeProcessError.process("seek inherited descriptor")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(4096, limit + 1))
        while true {
            let count = LibC.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw RuntimeProcessError.process("read inherited descriptor")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= limit else {
                throw RuntimeProcessError.invalidConfiguration("inherited descriptor limit")
            }
        }
        return data
    }
}
