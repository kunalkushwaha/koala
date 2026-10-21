// Moved unchanged from ProductionVZWorker.swift (L01C1): the VZ backend is
// macOS-only and excluded on Linux (Cloud Hypervisor backend: L07).
import Containerization
import ContainerizationError
import ContainerizationExtras
import Darwin
import Foundation
import KoalaNetwork
@preconcurrency import Virtualization
import KoalaCore

private struct WorkerDeviceExtension: VZInstanceExtension {
    let full: Bool

    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>, storageDeviceCount: Int,
        mountsByID: [String: [Containerization.Mount]]
    ) throws {
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        if full {
            guard let loader = config.bootLoader as? VZLinuxBootLoader else {
                throw WorkerError.backend("expected Linux direct boot")
            }
            var tokens = loader.commandLine.split(separator: " ").map(String.init)
            tokens.removeAll { $0 == "ro" || $0.hasPrefix("init=") }
            tokens += ["rw", "init=/sbin/init", "systemd.unified_cgroup_hierarchy=1",
                       "systemd.legacy_systemd_cgroup_controller=0"]
            loader.commandLine = tokens.joined(separator: " ")
        }
        try config.validate()
    }
}

private struct WorkerVMM: VirtualMachineManager {
    let base: VZVirtualMachineManager
    let full: Bool

    init(kernel: URL, initialFilesystem: Containerization.Mount, full: Bool) {
        base = VZVirtualMachineManager(
            kernel: Kernel(path: kernel, platform: .linuxArm),
            initialFilesystem: initialFilesystem)
        self.full = full
    }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(WorkerDeviceExtension(full: full))
        return try base.create(config: StandardVMConfig(configuration: configuration))
    }
}

private final class WorkerInterface: Interface, VZInterface, @unchecked Sendable {
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address?
    let ipv6Address: CIDRv6? = nil
    let ipv6Gateway: IPv6Address? = nil
    let macAddress: MACAddress?
    let mtu: UInt32 = 1500
    private let handle: FileHandle

    init(handle: FileHandle) throws {
        self.handle = handle
        ipv4Address = try CIDRv4("192.168.127.2/24")
        ipv4Gateway = try IPv4Address("192.168.127.1")
        macAddress = try MACAddress("5a:94:ef:e4:0c:ee")
    }

    func device() throws -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        guard let address = VZMACAddress(string: "5a:94:ef:e4:0c:ee") else {
            throw WorkerError.backend("invalid static guest MAC")
        }
        device.macAddress = address
        let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: handle)
        attachment.maximumTransmissionUnit = Int(mtu); device.attachment = attachment
        return device
    }
}

public actor ContainerizationVZBackend: VirtualMachineBackend, GuestExecutionBackend,
    GuestExecutionStreamBinding, ExecutionStreamControlling, GuestTransferBackend,
    GuestSecretDelivering, NetworkReattaching {
    private struct GuestProcessRecord: Sendable {
        var process: LinuxProcess?
        let input: GuestExecutionInput
        let output: GuestExecutionOutputPump
        let mode: ExecutionStreamMode
        var observation: GuestExecutionObservation
    }

    private var container: LinuxContainer?
    private var virtualMachine: (any VirtualMachineInstance)?
    private var profile: WorkerProfile?
    private var controlFilesystemMounted = false
    private var guestProcesses: [String: GuestProcessRecord] = [:]
    private var streamHub: ExecutionStreamHub?
    /// Environment-mode secrets added to every execution in this VM (W06B2).
    private var secretEnvironment: [(String, String)] = []
    /// Whether boot mounts a private tmpfs at `/run/secrets` (lean).
    private var secretDirectory = false

    public init() {}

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
        try Self.validatePlanFiles(plan)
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
        // VZSharedDirectory takes readOnly from the "ro" option, so read-only
        // shares are enforced by the hypervisor as well as the guest mount.
        let shares = (plan.shareDirectories ?? []).map { share in
            Containerization.Mount.share(
                source: share.path,
                destination: WorkerBackendChecks.volumeMountDestination(
                    profile: plan.profile, destination: share.destination),
                options: share.readOnly ? ["ro"] : [])
        }
        let vmm = WorkerVMM(
            kernel: URL(fileURLWithPath: plan.kernelPath), initialFilesystem: initial,
            full: plan.profile == .full)
        let mountSecretDirectory = secretDirectory
        let value = try LinuxContainer(
            "koala-\(UUID().uuidString.lowercased())", rootfs: root,
            writableLayer: writable, vmm: vmm,
            vm: VMResources(
                cpus: plan.cpuCount, memoryInBytes: UInt64(plan.memoryMiB) << 20)
        ) { config in
            config.cpus = plan.cpuCount
            config.memoryInBytes = UInt64(plan.memoryMiB) << 20
            if let network {
                config.interfaces = [try WorkerInterface(handle: network.fileHandle)]
                config.dns = DNS(nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:2"])
            }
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
            config.bootLog = .fileHandle(serialOutput)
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
        do {
            try await value.create(); try await value.start()
            virtualMachine = try await value.withVirtualMachineInstance { $0 }
        } catch {
            try? await value.stop(); container = nil; virtualMachine = nil; profile = nil
            controlFilesystemMounted = false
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
                    "$B grep -qx koala-runtime-persistence-v1 /var/lib/koala/runtime-persistence-v1; $B sync"
                : "set -e; mkdir -p /var/lib/koala; " +
                    "test -f /var/lib/koala/runtime-persistence-v1 || " +
                    "printf koala-runtime-persistence-v1 >/var/lib/koala/runtime-persistence-v1; " +
                    "grep -qx koala-runtime-persistence-v1 " +
                    "/var/lib/koala/runtime-persistence-v1; sync"
            arguments = [
                shell, "-c",
                command,
            ]
        case .full:
            arguments = [
                "/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec",
                "client", "set -e; systemctl is-system-running --wait >/dev/null; " +
                "test -S /run/docker.sock; mkdir -p /var/lib/koala; " +
                "test -f /var/lib/koala/runtime-persistence-v1 || " +
                "printf koala-runtime-persistence-v1 >" +
                "/var/lib/koala/runtime-persistence-v1; " +
                "grep -qx koala-runtime-persistence-v1 " +
                "/var/lib/koala/runtime-persistence-v1; sync",
            ]
        }
        let process = try await container.exec("ready-\(UUID().uuidString)") { config in
            config.arguments = arguments; config.capabilities = .allCapabilities
        }
        do {
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: Int64(timeoutSeconds))
            try await process.delete()
            guard status.exitCode == 0 else {
                throw WorkerError.incompatible("guest readiness exit \(status.exitCode)")
            }
        } catch {
            try? await process.delete(); throw error
        }
    }

    public func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        guard let container else { throw WorkerError.invalidPhase("backend absent") }
        if profile == .full {
            let process = try await container.exec("shutdown-\(UUID().uuidString)") { config in
                config.arguments = [
                    "/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec",
                    "client", "systemctl poweroff",
                ]
                config.capabilities = .allCapabilities
            }
            try? await process.start()
            _ = try? await process.wait(timeoutInSeconds: Int64(min(timeoutSeconds, 10)))
            try? await process.delete()
            for _ in 0..<(max(1, timeoutSeconds) * 10) {
                if try await observedState() == "stopped" { return }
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
    }

    public func forceStop() async throws {
        guard let container else { throw WorkerError.invalidPhase("backend absent") }
        try await container.stop()
    }

    /// C09F1: the VM's network device gets the new packet endpoint, with
    /// the boot MTU, on the VM's queue. The old endpoint's peer is gone.
    public func reattachNetwork(fileHandle: FileHandle) async throws {
        guard let instance = virtualMachine as? VZVirtualMachineInstance else {
            throw WorkerError.backend("network reattach: no running VM")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            instance.vmQueue.async {
                guard instance.vzVirtualMachine.state == .running,
                      let device = instance.vzVirtualMachine.networkDevices.first else {
                    continuation.resume(throwing: WorkerError.backend("network reattach: no network device"))
                    return
                }
                let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
                attachment.maximumTransmissionUnit = 1500
                device.attachment = attachment
                continuation.resume()
            }
        }
    }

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

    /// The backend-independent preflight (WorkerBackendChecks), then VZ's own
    /// check that each disk image opens as a VZ attachment.
    private static func validatePlanFiles(_ plan: WorkerLaunchPlan) throws {
        try WorkerBackendChecks.validatePlanFiles(plan)
        for disk in plan.diskAttachments {
            do {
                _ = try VZDiskImageStorageDeviceAttachment(
                    url: URL(fileURLWithPath: disk.path), readOnly: disk.readOnly)
            } catch { throw WorkerError.invalidPlan("disk attachment: \(error)") }
        }
    }

    private func observeExit(executionID: String, process: LinuxProcess) async {
        do {
            let exit = try await process.wait()
            if let output = guestProcesses[executionID]?.output {
                try? await output.flush()
            }
            let result = try await readGuestFile(
                "/var/lib/koala/executions/\(executionID).result")
            let observation = try WorkerBackendChecks.parseGuestResult(
                result, observedAt: Self.timestamp(exit.exitedAt))
            if var record = guestProcesses[executionID] {
                record.observation = observation
                record.process = nil
                guestProcesses[executionID] = record
            }
            try? await process.delete()
        } catch {
            // Keep the last proven state. Run termination reconciliation owns loss.
            try? await process.delete()
            if var record = guestProcesses[executionID] {
                record.process = nil
                guestProcesses[executionID] = record
            }
        }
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
