// L07D: the worker backend on containerization, for either hypervisor. Boot,
// readiness, stop, execution, streams, transfer and secrets go through
// `LinuxContainer` and the guest's vminitd, as on macOS since C07; what
// differs by hypervisor is a `WorkerMachine`: VZ on macOS
// (VZWorkerMachine.swift, the name `ContainerizationVZBackend` kept) and
// Cloud Hypervisor on Linux (CHWorkerMachine.swift).
import Containerization
import ContainerizationError
import ContainerizationExtras
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import KoalaNetwork
import KoalaCore

/// What `ContainerizationBackend` needs from a hypervisor (L07D).
public protocol WorkerMachine: Sendable {
    /// The hypervisor's own check of the plan, after the shared preflight.
    func validate(plan: WorkerLaunchPlan) throws
    /// A container identifier the hypervisor's paths can hold.
    func containerID() -> String
    /// The manager that creates this plan's VM.
    func manager(plan: WorkerLaunchPlan, initialFilesystem: Containerization.Mount) throws -> any VirtualMachineManager
    /// Where the guest's console goes; the serial output must receive it.
    func bootLog(serialOutput: FileHandle) throws -> BootLog
    /// The VM's network device on the session's packet endpoint.
    func interface(network: WorkerNetworkAttachment) throws -> any Interface
    /// C09F1: the running VM's device moves to a new packet endpoint.
    func reattachNetwork(_ instance: any VirtualMachineInstance, fileHandle: FileHandle) async throws
    /// After the VM has stopped (or failed to boot).
    func stopped() async
    /// Whether the guest has powered itself off though the VM still reads as
    /// running (Cloud Hypervisor exits; containerization's state does not
    /// follow). VZ reports a guest power-off as stopped, so it answers false.
    func guestPoweredOff() async -> Bool
}

public actor ContainerizationBackend: VirtualMachineBackend, GuestExecutionBackend,
    GuestExecutionStreamBinding, ExecutionStreamControlling, GuestTransferBackend,
    GuestSecretDelivering, NetworkReattaching, MachineExitObserving, GuestStatisticsReporting,
    GuestReadinessNoting {
    private struct GuestProcessRecord: Sendable {
        var process: LinuxProcess?
        let input: GuestExecutionInput
        let output: GuestExecutionOutputPump
        let mode: ExecutionStreamMode
        var observation: GuestExecutionObservation
        /// C15: the host killed the wrapper itself (a cancel's last resort, a
        /// failed stream): its missing result is enforcement's to resolve.
        var killedByHost = false
    }

    private var container: LinuxContainer?
    private var virtualMachine: (any VirtualMachineInstance)?
    private var profile: WorkerProfile?
    private var controlFilesystemMounted = false
    /// C21: the failed units that aren't Koala's, from the last full check.
    private var degradedUnits: String?
    private var guestProcesses: [String: GuestProcessRecord] = [:]
    /// C15: the first execution whose wrapper exited without a readable result.
    private var unrecordedExecution: String?
    private var streamHub: ExecutionStreamHub?
    /// Environment-mode secrets added to every execution in this VM (W06B2).
    private var secretEnvironment: [(String, String)] = []
    /// Whether boot mounts a private tmpfs at `/run/secrets` (lean).
    private var secretDirectory = false
    /// C15A: the resolver text (with a network) and hostname the readiness
    /// check writes for a lean VM with the control filesystem, instead of
    /// containerization's writes at boot.
    private var leanResolver: String?
    private var leanHostname: String?

    private let machine: any WorkerMachine
    private let statistics = GuestStatisticsGate()

    public init(machine: any WorkerMachine) { self.machine = machine }

    /// W17B: the workload container's cgroup figures from vminitd. The agent
    /// is dialled outside `LinuxContainer`'s state lock, so a silent guest
    /// can't block `stop`, `exec` or copies. Only process, memory and CPU
    /// are asked for: the other categories carry guest-chosen names.
    public func guestStatistics() async -> GuestStatistics {
        guard let container, let virtualMachine else { return .unavailable("the VM is not running") }
        let id = container.id
        return await statistics.run {
            let agent = try await virtualMachine.dialAgent()
            let all: [ContainerStatistics]
            do {
                all = try await agent.containerStatistics(containerIDs: [id], categories: [.process, .memory, .cpu])
            } catch {
                try? await agent.close()
                throw error
            }
            try? await agent.close()
            guard let figures = all.first(where: { $0.id == id }), let memory = figures.memory,
                  let cpu = figures.cpu, let process = figures.process else {
                return .unavailable("the guest reported no figures for the workload")
            }
            return .reported(memoryBytes: memory.usageBytes, memoryLimitBytes: memory.limitBytes,
                             cpuMicroseconds: cpu.usageUsec, processes: process.current)
        }
    }

    public func deliverSecrets(_ material: GuestSecretMaterial) async throws {
        var environment: [(String, String)] = []
        let files = material.references.compactMap { reference -> String? in
            if case .file(let destination) = reference.target { return destination }
            return nil
        }
        if files.contains(where: { $0.hasPrefix("/run/secrets/") }) {
            guard try await runTransferAgent(arguments: ["secrets-dir"]) == 0 else {
                throw WorkerError.backend("secret directory")
            }
        }
        for (index, reference) in material.references.enumerated() {
            switch reference.target {
            case .file(let destination):
                var value = material.withValue(at: index) { Data($0) }
                defer { value.resetBytes(in: 0..<value.count) }
                let agent = try await startTransferAgent(arguments: ["install-secret", destination])
                do { try await agent.write(value) } catch {
                    await agent.kill(); throw WorkerError.backend("secret file")
                }
                await agent.closeInput()
                while (try? await agent.read()) ?? nil != nil {}
                guard await agent.wait() == 0 else { throw WorkerError.backend("secret file") }
            case .environment(let variable):
                let value = material.withValue(at: index) { String(decoding: $0, as: UTF8.self) }
                environment.append((variable, value))
            }
        }
        secretEnvironment = environment
    }

    public func clearSecrets() async { secretEnvironment = [] }

    public func requireSecretDirectory() async { secretDirectory = true }

    public func bind(streamHub: ExecutionStreamHub) throws {
        guard self.streamHub == nil, container == nil else {
            throw WorkerError.invalidPhase("execution stream binding")
        }
        self.streamHub = streamHub
    }

    public func boot(
        plan: WorkerLaunchPlan, serialOutput: FileHandle,
        network: WorkerNetworkAttachment?
    ) async throws {
        guard container == nil else { throw WorkerError.invalidPhase("backend already booted") }
        if let network, !network.activated {
            throw WorkerError.invalidPlan("network session is not activated")
        }
        try validatePlanFiles(plan)
        let initial = Containerization.Mount.block(
            format: "ext4", source: plan.initialFilesystemPath, destination: "/",
            options: plan.profile == .lean ? ["ro"] : [])
        let root = Containerization.Mount.block(
            format: "ext4", source: plan.rootFilesystemPath, destination: "/", options: ["ro"])
        let writable = Containerization.Mount.block(
            format: "ext4", source: plan.writableFilesystemPath, destination: "/")
        let control = plan.controlFilesystemPath.map {
            Containerization.Mount.block(
                format: "ext4", source: $0, destination: "/run/koala-control",
                options: ["ro"])
        }
        let volumes = (plan.volumeFilesystems ?? []).map { volume in
            return Containerization.Mount.block(
                format: "ext4", source: volume.path,
                destination: WorkerBackendChecks.volumeMountDestination(
                    profile: plan.profile, destination: volume.destination),
                options: volume.readOnly ? ["ro"] : [])
        }
        // The "ro" option makes the hypervisor enforce read-only shares as well
        // as the guest mount (VZSharedDirectory; virtiofsd, L07E).
        let shares = (plan.shareDirectories ?? []).map { share in
            Containerization.Mount.share(
                source: share.path,
                destination: WorkerBackendChecks.volumeMountDestination(
                    profile: plan.profile, destination: share.destination),
                options: share.readOnly ? ["ro"] : [])
        }
        let vmm = try machine.manager(plan: plan, initialFilesystem: initial)
        let interface = try network.map { try machine.interface(network: $0) }
        let bootLog = try machine.bootLog(serialOutput: serialOutput)
        let mountSecretDirectory = secretDirectory
        let resolverByReadiness = plan.profile == .lean && plan.controlFilesystemPath != nil
        let containerID = machine.containerID()
        let value = try LinuxContainer(
            containerID, rootfs: root,
            writableLayer: writable, vmm: vmm,
            vm: VMResources(
                cpus: plan.cpuCount, memoryInBytes: UInt64(plan.memoryMiB) << 20)
        ) { config in
            config.cpus = plan.cpuCount
            config.memoryInBytes = UInt64(plan.memoryMiB) << 20
            if let interface {
                config.interfaces = [interface]
                // C15A: a lean VM's readiness check writes the resolver only
                // when it differs; `configureDns` writes a new file every
                // boot, which a full disk can't take.
                if !resolverByReadiness {
                    config.dns = WorkerBackendChecks.guestDNS
                }
            }
            // C15A: with no hostname, the guest writes no /etc/hostname at
            // boot; the readiness check sets it (the same container ID).
            if resolverByReadiness { config.hostname = "" }
            if let control { config.mounts.append(control) }
            config.mounts.append(contentsOf: volumes)
            config.mounts.append(contentsOf: shares)
            let isolated = plan.controlFilesystemPath != nil
            let shell = isolated ? "/run/koala-control/bin/sh" : "/bin/sh"
            let idle = isolated
                ? "trap 'exit 0' TERM INT; while :; do /run/koala-control/bin/busybox sleep 1; done"
                : "trap 'exit 0' TERM INT; while :; do sleep 1; done"
            config.process.arguments = [
                shell, "-c", idle,
            ]
            config.process.capabilities = .allCapabilities
            config.bootLog = bootLog
            if mountSecretDirectory, plan.profile == .lean {
                // Secret files live only in guest memory, closed to other users.
                config.mounts.append(.any(
                    type: "tmpfs", source: "tmpfs", destination: "/run/secrets",
                    options: ["mode=0700", "nosuid", "nodev", "noexec", "size=8m"]))
            }
            if plan.profile == .full {
                config.mounts.append(.any(
                    type: "none", source: "/mnt/koala-host/root", destination: "/host",
                    options: ["rbind", "rw"]))
                config.maskedPaths = []; config.readonlyPaths = []
            }
        }
        container = value
        profile = plan.profile
        controlFilesystemMounted = plan.controlFilesystemPath != nil
        leanResolver = resolverByReadiness && interface != nil ? WorkerBackendChecks.leanResolver : nil
        leanHostname = resolverByReadiness ? containerID : nil
        do {
            try await value.create(); try await value.start()
            virtualMachine = try await value.withVirtualMachineInstance { $0 }
        } catch {
            try? await value.stop(); container = nil; virtualMachine = nil; profile = nil
            controlFilesystemMounted = false; leanResolver = nil; leanHostname = nil
            await machine.stopped()
            throw WorkerError.backend("boot: \(error)")
        }
    }

    public func start(
        executionID: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> GuestExecutionObservation {
        guard let container, let profile, let streamHub else {
            throw GuestExecutionDispatchError.definitelyNotStarted
        }
        guard guestProcesses[executionID] == nil else {
            return try await query(executionID: executionID)
        }
        let input = GuestExecutionInput()
        let output = GuestExecutionOutputPump(
            executionID: executionID, hub: streamHub
        ) { [weak self] reason in
            await self?.failStream(executionID: executionID, reason: reason)
        }
        let stdout = output.writer(channel: spec.terminal ? .pty : .stdout)
        let stderr = spec.terminal ? nil : output.writer(channel: .stderr)
        let configuration: LinuxProcessConfiguration
        do {
            configuration = try WorkerBackendChecks.executionConfiguration(
                executionID: executionID, profile: profile, spec: spec,
                controlFilesystemMounted: controlFilesystemMounted,
                secretEnvironment: secretEnvironment,
                stdin: input, stdout: stdout, stderr: stderr)
        } catch {
            throw GuestExecutionDispatchError.definitelyNotStarted
        }
        let process: LinuxProcess
        do {
            process = try await container.exec(executionID, configuration: configuration)
        } catch {
            throw GuestExecutionDispatchError.definitelyNotStarted
        }
        guestProcesses[executionID] = GuestProcessRecord(
            process: process, input: input, output: output,
            mode: spec.terminal ? .pty : .pipes, observation: .unknown)
        do {
            try await process.start()
        } catch let error as ContainerizationError
            where error.code == .invalidArgument || error.code == .notFound {
            try? await process.delete()
            guestProcesses.removeValue(forKey: executionID)
            throw GuestExecutionDispatchError.definitelyNotStarted
        } catch {
            Task { await self.observeExit(executionID: executionID, process: process) }
            Self.writeDiagnostic("execution start outcome unknown: \(error)")
            throw GuestExecutionDispatchError.outcomeUnknown
        }
        let running = GuestExecutionObservation.running(observedAt: Self.timestamp(Date()))
        guestProcesses[executionID]?.observation = running
        Task { await self.observeExit(executionID: executionID, process: process) }
        return running
    }

    public func query(executionID: String) async throws -> GuestExecutionObservation {
        guestProcesses[executionID]?.observation ?? .unknown
    }

    public func cancel(
        executionID: String, graceNanoseconds: UInt64
    ) async throws -> GuestExecutionCancellationResult {
        guard let process = guestProcesses[executionID]?.process else {
            return GuestExecutionCancellationResult(
                observation: guestProcesses[executionID]?.observation ?? .unknown,
                killSent: false)
        }
        try await process.kill(.term)
        if graceNanoseconds > 0 { try? await Task.sleep(nanoseconds: graceNanoseconds) }
        if let observation = guestProcesses[executionID]?.observation,
           WorkerBackendChecks.isTerminal(observation) {
            return GuestExecutionCancellationResult(
                observation: observation, killSent: false)
        }
        // koala-exec-status turns SIGUSR2 into SIGKILL for the whole workload
        // group and still records the result; SIGKILL itself would only kill
        // the wrapper and orphan the workload.
        try await process.kill(Containerization.Signal(rawValue: Self.linuxSIGUSR2))
        for _ in 0..<100 {
            if let observation = guestProcesses[executionID]?.observation,
               WorkerBackendChecks.isTerminal(observation) {
                return GuestExecutionCancellationResult(
                    observation: observation, killSent: true)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // The wrapper did not respond: kill it as a last resort. The result
        // stays unobserved, so enforcement escalates to a VM stop. (In the
        // full profile this kills the broker client; the broker then sends
        // the wrapper SIGUSR2.)
        guestProcesses[executionID]?.killedByHost = true
        try await process.kill(.kill)
        for _ in 0..<100 {
            if let observation = guestProcesses[executionID]?.observation,
               WorkerBackendChecks.isTerminal(observation) {
                return GuestExecutionCancellationResult(
                    observation: observation, killSent: true)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return GuestExecutionCancellationResult(
            observation: guestProcesses[executionID]?.observation ?? .unknown,
            killSent: true)
    }

    public func writeInput(executionID: String, bytes: Data) async throws {
        guard let record = guestProcesses[executionID], record.process != nil else {
            throw ExecutionStreamFailure.invalidExecution
        }
        try record.input.write(bytes)
    }

    public func closeStdin(executionID: String) async throws {
        guard let record = guestProcesses[executionID], record.process != nil else {
            throw ExecutionStreamFailure.invalidExecution
        }
        _ = record.input.finish()
    }

    public func resize(
        executionID: String, columns: UInt16, rows: UInt16
    ) async throws {
        guard let record = guestProcesses[executionID], let process = record.process,
              record.mode == .pty else {
            throw ExecutionStreamFailure.invalidResize
        }
        try await process.resize(to: .init(width: columns, height: rows))
    }

    public func signal(
        executionID: String, signal: ExecutionStreamSignal
    ) async throws {
        guard let process = guestProcesses[executionID]?.process else {
            throw ExecutionStreamFailure.invalidExecution
        }
        let upstream: Containerization.Signal = switch signal {
        case .interrupt: .int
        case .terminate: .term
        case .hangup: .hup
        case .quit: .quit
        }
        try await process.kill(upstream)
    }

    public func failStream(executionID: String, reason: String) async {
        guard let process = guestProcesses[executionID]?.process else { return }
        Self.writeDiagnostic("execution stream failed \(executionID): \(reason)")
        guestProcesses[executionID]?.killedByHost = true
        try? await process.kill(.kill)
    }

    /// Copies a text file to stdout using only POSIX shell builtins,
    /// including a final line without a newline.
    static let linuxSIGUSR2: Int32 = 12

    @_spi(Testing) public func readGuestFile(
        _ path: String, limit: Int = 4096
    ) async throws -> Data {
        guard let container, let profile, path.hasPrefix("/"),
              path.utf8.count <= 4096, !path.contains("\0"),
              (1...(1 << 20)).contains(limit) else {
            throw WorkerError.invalidPlan("guest evidence path or bound")
        }
        let output = BoundedExecutionResultWriter(limit: limit)
        let isolated = controlFilesystemMounted
        let process = try await container.exec("read-\(UUID().uuidString.lowercased())") { config in
            switch profile {
            case .lean:
                // A lean environment root may ship only a shell, so the read
                // uses shell builtins and reproduces the text exactly.
                config.arguments = isolated
                    ? ["/run/koala-control/bin/busybox", "cat", path]
                    : ["/bin/sh", "-c", WorkerBackendChecks.shellReadScript, "koala-read", path]
            case .full:
                config.arguments = [
                    "/bin/busybox", "chroot", "/host", "/bin/cat", path,
                ]
            }
            config.stdout = output
        }
        do {
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: 5)
            try await process.delete()
            guard status.exitCode == 0 else {
                throw WorkerError.backend("guest evidence read exit \(status.exitCode)")
            }
            return output.data
        } catch {
            try? await process.delete()
            throw error
        }
    }

    // MARK: Guest transfer agent

    /// The `koala-transfer` command, located like `koala-exec-status`.
    public func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess {
        guard let container, let profile else { throw WorkerError.invalidPhase("backend absent") }
        let input = TransferAgentInput()
        let killer = TransferStallKiller()
        let output = TransferAgentOutput { killer.fire() }
        let command = WorkerBackendChecks.transferAgentCommand(
            profile: profile, controlFilesystemMounted: controlFilesystemMounted)
        let process = try await container.exec("transfer-\(UUID().uuidString.lowercased())") {
            config in
            config.arguments = command + arguments
            config.stdin = input
            config.stdout = output
            config.stderr = TransferAgentDiagnostics()
        }
        do { try await process.start() } catch {
            try? await process.delete()
            throw error
        }
        let wrapper = ContainerizationTransferProcess(
            process: process, input: input, output: output)
        killer.arm { await wrapper.kill() }
        Task { await wrapper.monitor() }
        return wrapper
    }

    public func runTransferAgent(arguments: [String]) async throws -> Int32 {
        guard let container, let profile else { throw WorkerError.invalidPhase("backend absent") }
        let command = WorkerBackendChecks.transferAgentCommand(
            profile: profile, controlFilesystemMounted: controlFilesystemMounted)
        let process = try await container.exec("transfer-\(UUID().uuidString.lowercased())") {
            config in
            config.arguments = command + arguments
            config.stdout = TransferAgentDiagnostics()
            config.stderr = TransferAgentDiagnostics()
        }
        do {
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: 30)
            try? await process.delete()
            return status.exitCode
        } catch {
            try? await process.delete()
            throw error
        }
    }

    public func readTransferRecord(transferID: String) async throws -> Data? {
        guard UUID(uuidString: transferID)?.uuidString.lowercased() == transferID else {
            throw WorkerError.invalidPlan("transfer identity")
        }
        return try? await readGuestFile(
            "\(WorkerTransferEndpoint.stateDirectory)/\(transferID).committed", limit: 256)
    }

    public func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        guard let container else { throw WorkerError.invalidPhase("backend absent") }
        let arguments: [String]
        switch profile {
        case .lean:
            let shell = controlFilesystemMounted
                ? "/run/koala-control/bin/sh" : "/bin/sh"
            let command = controlFilesystemMounted
                ? "set -e; B=/run/koala-control/bin/busybox; $B mkdir -p /var/lib/koala; " +
                    "test -f /var/lib/koala/runtime-persistence-v1 || " +
                    "$B printf koala-runtime-persistence-v1 >/var/lib/koala/runtime-persistence-v1; " +
                    "$B grep -qx koala-runtime-persistence-v1 /var/lib/koala/runtime-persistence-v1; " +
                    (leanHostname == nil ? ""
                        : WorkerBackendChecks.leanGuestFilesScript(resolver: leanResolver != nil) + "; ") +
                    "$B sync"
                : "set -e; mkdir -p /var/lib/koala; " +
                    "test -f /var/lib/koala/runtime-persistence-v1 || " +
                    "printf koala-runtime-persistence-v1 >/var/lib/koala/runtime-persistence-v1; " +
                    "grep -qx koala-runtime-persistence-v1 " +
                    "/var/lib/koala/runtime-persistence-v1; sync"
            arguments = [
                shell, "-c",
                command,
            ] + (controlFilesystemMounted ? ["koala-ready", leanResolver ?? "", leanHostname ?? ""] : [])
        case .full:
            arguments = [
                "/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec",
                "client", WorkerBackendChecks.fullReadinessScript,
            ]
        }
        degradedUnits = nil
        // C21: the full check says why; its output is bounded in the script.
        let output = BoundedExecutionResultWriter(limit: 2048)
        let process = try await container.exec("ready-\(UUID().uuidString)") { config in
            config.arguments = arguments; config.capabilities = .allCapabilities
            if profile == .full { config.stdout = output }
        }
        do {
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: Int64(timeoutSeconds))
            try await process.delete()
            if profile == .full {
                switch WorkerBackendChecks.fullReadiness(exitCode: status.exitCode, output: output.data) {
                case .ready(let units): degradedUnits = units
                case .notReady(let reason): throw WorkerError.guestNotReady(reason)
                }
            } else {
                guard status.exitCode == 0 else {
                    throw WorkerError.incompatible("guest readiness exit \(status.exitCode)")
                }
            }
        } catch {
            try? await process.delete(); throw error
        }
    }

    public func readinessNote() async -> String? { degradedUnits }

    public func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        guard let container else { throw WorkerError.invalidPhase("backend absent") }
        if profile == .full {
            let process = try await container.exec("shutdown-\(UUID().uuidString)") { config in
                config.arguments = [
                    "/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec",
                    "client", WorkerBackendChecks.fullShutdownCommand,
                ]
                config.capabilities = .allCapabilities
            }
            try? await process.start()
            _ = try? await process.wait(timeoutInSeconds: Int64(min(timeoutSeconds, 10)))
            try? await process.delete()
            for _ in 0..<(max(1, timeoutSeconds) * 10) {
                if try await observedState() == "stopped" { await machine.stopped(); return }
                if await machine.guestPoweredOff() {
                    try? await container.stop()
                    await machine.stopped()
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            return
        }
        // W13 (design.md, stop): SIGTERM first. Every running execution,
        // the service's own command included, gets it through its wrapper,
        // which passes it to the workload's process group (as execution
        // cancel does). Up to 10 s for them to finish, within the stop's own
        // budget; then the container stop below kills whatever remains.
        let running = guestProcesses.values.compactMap { record in
            WorkerBackendChecks.isTerminal(record.observation) ? nil : record.process
        }
        for process in running { try? await process.kill(.term) }
        if !running.isEmpty {
            let tenths = min(10, max(0, timeoutSeconds - 5)) * 10
            for _ in 0..<tenths {
                if guestProcesses.values.allSatisfy({ $0.process == nil || WorkerBackendChecks.isTerminal($0.observation) }) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try await container.stop()
        await machine.stopped()
    }

    public func forceStop() async throws {
        guard let container else { throw WorkerError.invalidPhase("backend absent") }
        try await container.stop()
        await machine.stopped()
    }

    /// C09F1: the VM's network device gets the new packet endpoint.
    public func reattachNetwork(fileHandle: FileHandle) async throws {
        guard let virtualMachine else { throw WorkerError.backend("network reattach: no running VM") }
        try await machine.reattachNetwork(virtualMachine, fileHandle: fileHandle)
    }

    /// L07G3: the machine is gone (only once booted): its state is stopped,
    /// or the hypervisor no longer answers.
    public func machineExited() async -> Bool {
        guard virtualMachine != nil else { return false }
        if (try? await observedState()) == "stopped" { return true }
        return await machine.guestPoweredOff()
    }

    public func unrecordedResult() async -> String? { unrecordedExecution }

    public func observedState() async throws -> String {
        guard let virtualMachine else { return "absent" }
        return switch virtualMachine.state {
        case .stopped: "stopped"
        case .running: "running"
        case .starting: "starting"
        case .stopping: "stopping"
        case .unknown: "unknown"
        @unknown default: "unknown"
        }
    }

    /// The backend-independent preflight (WorkerBackendChecks), then the
    /// hypervisor's own.
    private func validatePlanFiles(_ plan: WorkerLaunchPlan) throws {
        try WorkerBackendChecks.validatePlanFiles(plan)
        try machine.validate(plan: plan)
    }

    private func observeExit(executionID: String, process: LinuxProcess) async {
        let exit: ExitStatus
        do {
            exit = try await process.wait()
        } catch {
            // Keep the last proven state. Run termination reconciliation owns loss.
            try? await process.delete()
            if var record = guestProcesses[executionID] {
                record.process = nil
                guestProcesses[executionID] = record
            }
            return
        }
        if let output = guestProcesses[executionID]?.output {
            try? await output.flush()
        }
        var startedAt: String?
        if case .running(let at)? = guestProcesses[executionID]?.observation { startedAt = at }
        let observedAt = WorkerBackendChecks.exitTime(exitedAt: exit.exitedAt, startedAt: startedAt)
        let observation = await Self.guestResult(observedAt: observedAt) {
            try await self.readGuestFile("/var/lib/koala/executions/\(executionID).result")
        }
        if var record = guestProcesses[executionID] {
            // C15: without a result the execution stays running here; the
            // worker stops the VM (unrecordedResult), and the manager then
            // records it lost, as for any run that ends unexpectedly. After
            // the host's own kill, enforcement stops the VM instead, as before.
            if let observation { record.observation = observation }
            else if !record.killedByHost, unrecordedExecution == nil { unrecordedExecution = executionID }
            record.process = nil
            guestProcesses[executionID] = record
        }
        try? await process.delete()
    }

    /// C15: the result of a wrapper that has exited, or nil when it can't be
    /// read (after a few tries) or isn't valid (the guest's disk is full or
    /// damaged). The outcome is then unknown; no exit code is made up.
    static func guestResult(
        observedAt: String, attempts: Int = 3, read: @Sendable () async throws -> Data
    ) async -> GuestExecutionObservation? {
        var data: Data?
        for attempt in 1...attempts {
            if let value = try? await read() { data = value; break }
            if attempt < attempts { try? await Task.sleep(nanoseconds: 200_000_000) }
        }
        guard let data else { return nil }
        return try? WorkerBackendChecks.parseGuestResult(data, observedAt: observedAt)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func writeDiagnostic(_ value: String) {
        let normalized = value.replacingOccurrences(of: "\n", with: " ")
        let bounded = String(normalized.prefix(1024)) + "\n"
        try? FileHandle.standardError.write(contentsOf: Data(bounded.utf8))
    }
}

private final class BoundedExecutionResultWriter: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()

    init(limit: Int) { self.limit = limit }

    var data: Data { lock.withLock { storage } }

    func write(_ data: Data) throws {
        try lock.withLock {
            guard storage.count <= limit - data.count else {
                throw WorkerError.backend("guest execution result is oversized")
            }
            storage.append(data)
        }
    }

    func close() throws {}
}
