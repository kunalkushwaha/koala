import Containerization
import ContainerizationError
import ContainerizationExtras
import Darwin
import Foundation
import KoalaNetwork
@preconcurrency import Virtualization
import KoalaCore

public struct WorkerNetworkAttachment: @unchecked Sendable {
    public let fileHandle: FileHandle
    public let activated: Bool
    private let revokeHandler: @Sendable () async throws -> Void
    public init(
        fileHandle: FileHandle, activated: Bool,
        revoke: (@Sendable () async throws -> Void)? = nil
    ) {
        self.fileHandle = fileHandle; self.activated = activated
        self.revokeHandler = revoke ?? { try fileHandle.close() }
    }
    public func revoke() async throws { try await revokeHandler() }

    public init(
        opened: NetworkSessionOpenResult, activation: NetworkSessionObservation,
        provider: any NetworkSessionProvider
    ) throws {
        guard activation.handle == opened.handle, activation.phase == .active,
              activation.helperAlive else {
            throw WorkerError.invalidPlan("network session is not active")
        }
        fileHandle = opened.packetEndpoint.fileHandle; activated = true
        revokeHandler = { try await provider.closeSession(opened.handle) }
    }
}

/// C09F1: a backend whose running VM can take a new packet endpoint for its
/// network device (`VZNetworkDevice.attachment` is settable while running).
public protocol NetworkReattaching: Sendable {
    func reattachNetwork(fileHandle: FileHandle) async throws
}

public protocol VirtualMachineBackend: Sendable {
    func boot(
        plan: WorkerLaunchPlan, serialOutput: FileHandle,
        network: WorkerNetworkAttachment?
    ) async throws
    func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws
    func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws
    func forceStop() async throws
    func observedState() async throws -> String
}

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
                destination: Self.volumeMountDestination(
                    profile: plan.profile, destination: volume.destination),
                options: volume.readOnly ? ["ro"] : [])
        }
        // VZSharedDirectory takes readOnly from the "ro" option, so read-only
        // shares are enforced by the hypervisor as well as the guest mount.
        let shares = (plan.shareDirectories ?? []).map { share in
            Containerization.Mount.share(
                source: share.path,
                destination: Self.volumeMountDestination(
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
            configuration = try Self.executionConfiguration(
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
           Self.isTerminal(observation) {
            return GuestExecutionCancellationResult(
                observation: observation, killSent: false)
        }
        // koala-exec-status turns SIGUSR2 into SIGKILL for the whole workload
        // group and still records the result; SIGKILL itself would only kill
        // the wrapper and orphan the workload.
        try await process.kill(Containerization.Signal(rawValue: Self.linuxSIGUSR2))
        for _ in 0..<100 {
            if let observation = guestProcesses[executionID]?.observation,
               Self.isTerminal(observation) {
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
               Self.isTerminal(observation) {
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

    @_spi(Testing) public static let shellReadScript =
        "exec < \"$1\" || exit 1; " +
        "while IFS= read -r line; do printf '%s\\n' \"$line\"; done; " +
        "[ -z \"$line\" ] || printf '%s' \"$line\""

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
                    : ["/bin/sh", "-c", Self.shellReadScript, "koala-read", path]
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
    static func transferAgentCommand(
        profile: WorkerProfile, controlFilesystemMounted: Bool
    ) -> [String] {
        switch profile {
        case .lean:
            return [controlFilesystemMounted
                ? "/run/koala-control/usr/local/sbin/koala-transfer"
                : "/usr/local/sbin/koala-transfer"]
        case .full:
            return ["/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-transfer"]
        }
    }

    public func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess {
        guard let container, let profile else { throw WorkerError.invalidPhase("backend absent") }
        let input = TransferAgentInput()
        let killer = TransferStallKiller()
        let output = TransferAgentOutput { killer.fire() }
        let command = Self.transferAgentCommand(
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
        let command = Self.transferAgentCommand(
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
            Self.isTerminal(record.observation) ? nil : record.process
        }
        for process in running { try? await process.kill(.term) }
        if !running.isEmpty {
            let tenths = min(10, max(0, timeoutSeconds - 5)) * 10
            for _ in 0..<tenths {
                if guestProcesses.values.allSatisfy({ $0.process == nil || Self.isTerminal($0.observation) }) { break }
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

    private static func validatePlanFiles(_ plan: WorkerLaunchPlan) throws {
        let volumes = plan.volumeFilesystems ?? []
        let shares = plan.shareDirectories ?? []
        let expectedSchema = !shares.isEmpty ? 4 : volumes.isEmpty ? 2 : 3
        guard plan.schemaVersion == expectedSchema,
              volumes.count <= 32, shares.count <= 32, (1...32).contains(plan.cpuCount),
              (256...262_144).contains(plan.memoryMiB),
              (1...300).contains(plan.bootTimeoutSeconds) else {
            throw WorkerError.invalidPlan("resource limits")
        }
        guard (plan.controlFilesystemPath == nil)
                == (plan.controlFilesystemIdentity == nil),
              plan.controlFilesystemPath == nil || plan.profile == .lean else {
            throw WorkerError.invalidPlan("control filesystem")
        }
        var files = [
            (plan.kernelPath, plan.kernelIdentity),
            (plan.initialFilesystemPath, plan.initialFilesystemIdentity),
            (plan.rootFilesystemPath, plan.rootFilesystemIdentity),
            (plan.writableFilesystemPath, plan.writableFilesystemIdentity),
        ]
        if let path = plan.controlFilesystemPath,
           let identity = plan.controlFilesystemIdentity {
            files.append((path, identity))
        }
        files.append(contentsOf: volumes.map { ($0.path, $0.identity) })
        let paths = files.map(\.0)
        let fileIdentities = files.map { "\($0.1.device):\($0.1.inode)" }
        guard Set(paths).count == paths.count,
              Set(fileIdentities).count == fileIdentities.count else {
            throw WorkerError.invalidPlan("duplicate disk role")
        }
        for (path, identity) in files {
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardizedFileURL.path == path else {
                throw WorkerError.invalidPlan("noncanonical path")
            }
            var value = stat()
            guard lstat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
                  value.st_uid == geteuid(), value.st_mode & 0o022 == 0,
                  UInt64(value.st_dev) == identity.device,
                  UInt64(value.st_ino) == identity.inode,
                  Int64(value.st_size) == identity.sizeBytes else {
                throw WorkerError.invalidPlan("unsafe artifact")
            }
        }
        let volumeDestinations = volumes.map(\.destination)
        let shareDestinations = shares.map(\.destination)
        guard volumeDestinations == volumeDestinations.sorted(),
              shareDestinations == shareDestinations.sorted(),
              (volumeDestinations + shareDestinations).allSatisfy(Self.validVolumeDestination) else {
            throw WorkerError.invalidPlan("volume destination")
        }
        for share in shares { try Self.verifyShare(share) }
        let destinations = volumeDestinations + shareDestinations
        for index in destinations.indices {
            for other in destinations.indices where other < index {
                guard !Self.pathsOverlap(destinations[index], destinations[other]) else {
                    throw WorkerError.invalidPlan("overlapping volume destination")
                }
            }
        }
        for disk in plan.diskAttachments {
            do {
                _ = try VZDiskImageStorageDeviceAttachment(
                    url: URL(fileURLWithPath: disk.path), readOnly: disk.readOnly)
            } catch { throw WorkerError.invalidPlan("disk attachment: \(error)") }
        }
    }

    /// Reopens a share without following links and requires the exact
    /// canonical path and identity the manager authorized.
    @_spi(Testing) public static func verifyShare(_ share: WorkerShareDirectory) throws {
        let descriptor = open(share.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkerError.invalidPlan("share source") }
        defer { close(descriptor) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var status = stat()
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0,
              String(cString: buffer) == share.path,
              fstat(descriptor, &status) == 0,
              UInt64(UInt32(bitPattern: status.st_dev)) == share.device,
              status.st_ino == share.inode else {
            throw WorkerError.invalidPlan("share identity")
        }
    }

    private static func validVolumeDestination(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", !path.hasSuffix("/"),
              !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.first == "",
              components.dropFirst().allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { return false }
        let reserved = [
            "/proc", "/sys", "/dev", "/run/koala-control",
            "/var/lib/koala/executions", "/mnt/koala-host",
        ]
        return !reserved.contains { pathsOverlap(path, $0) }
    }

    @_spi(Testing) public static func volumeMountDestination(
        profile: WorkerProfile, destination: String
    ) -> String {
        profile == .full ? "/host" + destination : destination
    }

    private static func pathsOverlap(_ first: String, _ second: String) -> Bool {
        first == second || first.hasPrefix(second + "/") || second.hasPrefix(first + "/")
    }

    static func executionConfiguration(
        executionID: String, profile: WorkerProfile, spec: WorkerExecutionSpec,
        controlFilesystemMounted: Bool = false,
        secretEnvironment: [(String, String)] = [],
        stdin: (any ReaderStream)? = nil, stdout: (any Writer)? = nil,
        stderr: (any Writer)? = nil
    ) throws -> LinuxProcessConfiguration {
        guard UUID(uuidString: executionID)?.uuidString.lowercased() == executionID,
              !spec.terminal || stderr == nil else {
            throw WorkerError.invalidPlan("execution wrapper identity or terminal IO")
        }
        let user = try numericUser(spec.user)
        let environment = spec.environment.keys.sorted().map {
            "\($0)=\(spec.environment[$0]!)"
        }
        let payload = [
            executionID, String(user.uid), String(user.gid), spec.cwd ?? "/",
            String(environment.count), String(spec.argv.count),
        ] + environment + spec.argv
        let arguments: [String]
        switch profile {
        case .lean:
            let helper = controlFilesystemMounted
                ? "/run/koala-control/usr/local/sbin/koala-exec-status"
                : "/usr/local/sbin/koala-exec-status"
            arguments = [helper, "run"] + payload
        case .full:
            // The broker runs the wrapper in systemd's PID, IPC, UTS and cgroup
            // namespaces, joined to this control container's mount namespace
            // and `/host` root so volumes and shares stay visible (W01D).
            arguments = [
                "/bin/busybox", "chroot", "/host",
                "/usr/local/sbin/koala-host-exec", "client-v4", spec.terminal ? "1" : "0",
            ] + payload
        }
        // Secret values reach the guest helper's own environment, never its
        // argv; the helper applies the named variables after the request's.
        var variables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        if !secretEnvironment.isEmpty {
            variables += secretEnvironment.map { "\($0.0)=\($0.1)" }
            variables.append("KOALA_SECRET_VARIABLES="
                + secretEnvironment.map(\.0).joined(separator: ","))
        }
        return LinuxProcessConfiguration(
            arguments: arguments,
            environmentVariables: variables,
            workingDirectory: "/", user: .init(),
            capabilities: .defaultOCICapabilities, terminal: spec.terminal,
            stdin: stdin, stdout: stdout, stderr: stderr)
    }

    static func parseGuestResult(
        _ data: Data, observedAt: String
    ) throws -> GuestExecutionObservation {
        guard data.count <= 4096, let value = String(data: data, encoding: .utf8),
              value.last == "\n" else {
            throw WorkerError.backend("invalid guest execution result")
        }
        let fields = value.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "v1", let code = Int32(fields[2]) else {
            throw WorkerError.backend("invalid guest execution result")
        }
        switch fields[1] {
        case "exit" where (0...255).contains(code):
            return .exited(code: code, observedAt: observedAt)
        case "signal" where (1...64).contains(code):
            return .signaled(signal: code, observedAt: observedAt)
        case "start_failed" where code > 0:
            return .startFailed(observedAt: observedAt, errno: code)
        default:
            throw WorkerError.backend("invalid guest execution result")
        }
    }

    private static func isTerminal(_ observation: GuestExecutionObservation) -> Bool {
        switch observation {
        case .exited, .signaled, .startFailed: true
        case .unknown, .running: false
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
            let observation = try Self.parseGuestResult(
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

    private static func numericUser(_ value: String?) throws -> (uid: UInt32, gid: UInt32) {
        guard let value, !value.isEmpty else { return (0, 0) }
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let uid = UInt32(fields[0]),
              let gid = fields.count == 2 ? UInt32(fields[1]) : 0 else {
            throw WorkerError.invalidPlan("execution user")
        }
        return (uid, gid)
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

public actor ProductionVZWorker {
    private let bootstrap: WorkerBootstrap
    private let plan: WorkerLaunchPlan
    private let backend: any VirtualMachineBackend
    private let streamBinding: (any GuestExecutionStreamBinding)?
    private let journal: WorkerJournal
    public nonisolated let executionEngine: WorkerExecutionEngine
    /// Runs the guest transfer agent; nil when the backend has none.
    public nonisolated let transferBackend: (any GuestTransferBackend)?
    public nonisolated let streamHub: ExecutionStreamHub
    private let serial = BoundedSerialRing()
    private let serialMirror: BoundedSerialFileMirror?
    private var serialPipe: Pipe?
    private var phase: WorkerPhase = .starting
    private var helperStatus: WorkerHelperStatus = .absent
    private var termination: WorkerTerminationEvidence?
    private var networkAttachment: WorkerNetworkAttachment?
    private var stopWaiters: [CheckedContinuation<WorkerTerminationEvidence, Never>] = []

    public init(
        bootstrap: WorkerBootstrap, plan: WorkerLaunchPlan, journalURL: URL,
        inheritedJournalDescriptor: Int32? = nil,
        inheritedSerialDescriptor: Int32? = nil,
        backend: any VirtualMachineBackend = ContainerizationVZBackend(),
        executionBackend: (any GuestExecutionBackend)? = nil,
        streamController: (any ExecutionStreamControlling)? = nil,
        transferBackend: (any GuestTransferBackend)? = nil
    ) throws {
        try Self.validate(bootstrap: bootstrap, plan: plan)
        self.bootstrap = bootstrap; self.plan = plan; self.backend = backend
        self.transferBackend = transferBackend ?? (backend as? any GuestTransferBackend)
        serialMirror = inheritedSerialDescriptor.map {
            BoundedSerialFileMirror(descriptor: $0)
        }
        let workerJournal: WorkerJournal
        if let inheritedJournalDescriptor {
            workerJournal = try WorkerJournal(
                inheritedDescriptor: inheritedJournalDescriptor,
                runID: bootstrap.runId, workerID: bootstrap.workerInstanceId)
        } else {
            workerJournal = try WorkerJournal(
                url: journalURL, runID: bootstrap.runId,
                workerID: bootstrap.workerInstanceId)
        }
        journal = workerJournal
        let selectedExecutionBackend = executionBackend
            ?? (backend as? any GuestExecutionBackend)
            ?? UnavailableGuestExecutionBackend()
        streamBinding = selectedExecutionBackend as? any GuestExecutionStreamBinding
        let selectedStreamController = streamController
            ?? (selectedExecutionBackend as? any ExecutionStreamControlling)
            ?? UnavailableExecutionStreamController()
        let workerStreamHub = try ExecutionStreamHub(
            runID: bootstrap.runId, controller: selectedStreamController)
        streamHub = workerStreamHub
        executionEngine = try WorkerExecutionEngine(
            journal: workerJournal, backend: selectedExecutionBackend,
            streamHub: workerStreamHub)
    }

    /// Ends a start that cannot proceed before any VM exists. Only the fixed
    /// `code` is journaled; the worker reports stopped.
    @discardableResult
    public func failBeforeBoot(code: String) -> WorkerObservation {
        guard phase == .starting else { return observation() }
        _ = try? journal.append(kind: "boot-failed", payload: ["code": code], durable: true)
        termination = WorkerTerminationEvidence(
            confirmed: true, forced: false, observedState: "absent",
            serialBytes: 0, serialDiscardedBytes: 0)
        phase = .stopped
        _ = try? journal.append(kind: "stopped", payload: ["forced": "false"], durable: true)
        resolveStopWaiters(termination!)
        return observation()
    }

    /// Starts the VM. A run whose spec names secrets passes the material the
    /// worker read from `secret-input`; only its entry count is journaled.
    public func start(network: WorkerNetworkAttachment? = nil,
                      secrets: GuestSecretMaterial? = nil) async throws -> WorkerObservation {
        guard phase == .starting else {
            throw WorkerError.invalidPhase(phase.rawValue)
        }
        guard journal.highWater == 0 else {
            throw WorkerError.invalidPhase(phase.rawValue)
        }
        defer { secrets?.clear() }
        if let secrets, !secrets.isEmpty {
            guard backend is any GuestSecretDelivering else {
                failBeforeBoot(code: "SECRET_DELIVERY_UNSUPPORTED")
                throw WorkerError.invalidPlan("secret delivery unsupported")
            }
            try journal.append(kind: "secrets-received", payload: ["count": "\(secrets.count)"],
                               durable: true)
            if secrets.needsSecretDirectory {
                await (backend as? any GuestSecretDelivering)?.requireSecretDirectory()
            }
        }
        if let network, !network.activated {
            throw WorkerError.invalidPlan("network session is not activated")
        }
        networkAttachment = network
        if network != nil { helperStatus = .ready }
        if let binding = streamBinding {
            try await binding.bind(streamHub: streamHub)
        }
        try journal.append(kind: "starting", payload: ["profile": plan.profile.rawValue], durable: true)
        FaultPoints.hit("worker.starting")
        let pipe = Pipe(); serialPipe = pipe
        let ring = serial
        let mirror = serialMirror
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                ring.append(data)
                mirror?.append(data)
            }
        }
        do {
            try await backend.boot(
                plan: plan, serialOutput: pipe.fileHandleForWriting, network: network)
            await waitForPendingSerialData()
            let early = serial.snapshot
            if !early.data.isEmpty {
                try journal.append(
                    kind: "serial-observed", payload: ["bytes": "\(early.data.count)"], durable: false)
            }
            try await backend.verifyReadiness(
                profile: plan.profile, timeoutSeconds: plan.bootTimeoutSeconds)
            try journal.append(
                kind: "persistence-probe-ok",
                payload: ["profile": plan.profile.rawValue], durable: true)
            // Secrets are in place before the VM is ever reported ready.
            if let secrets, !secrets.isEmpty, let delivering = backend as? any GuestSecretDelivering {
                do { try await delivering.deliverSecrets(secrets) }
                catch { throw WorkerError.backend("SECRET_DELIVERY_FAILED") }
                try journal.append(kind: "secrets-delivered",
                                   payload: ["count": "\(secrets.count)"], durable: true)
            }
            await waitForPendingSerialData()
            phase = .ready
            try journal.append(kind: "ready", payload: ["profile": plan.profile.rawValue], durable: true)
            FaultPoints.hit("worker.ready")
            return observation()
        } catch {
            _ = try? journal.append(kind: "boot-failed", payload: ["error": "\(error)"], durable: true)
            let evidence = await stop(force: true)
            if !evidence.confirmed { phase = .terminationUnknown }
            throw error
        }
    }

    public func stop(force: Bool, graceSeconds: Int = 15) async -> WorkerTerminationEvidence {
        if let termination { return termination }
        if phase == .stopping {
            return await withCheckedContinuation { stopWaiters.append($0) }
        }
        phase = .stopping
        _ = try? journal.append(kind: "stopping", payload: ["forced": "\(force)"], durable: true)
        FaultPoints.hit("worker.stopping")
        await (backend as? any GuestSecretDelivering)?.clearSecrets()
        var usedForce = force
        do {
            if force {
                do { try await backend.forceStop() }
                catch {
                    let state = try await backend.observedState()
                    guard state == "stopped" || state == "absent" else { throw error }
                }
            }
            else {
                try await backend.gracefulStop(profile: plan.profile, timeoutSeconds: graceSeconds)
                if try await backend.observedState() != "stopped" {
                    usedForce = true; try await backend.forceStop()
                }
            }
            let state = try await backend.observedState()
            if let networkAttachment {
                try await networkAttachment.revoke()
                self.networkAttachment = nil; helperStatus = .stopped
            }
            try serialPipe?.fileHandleForWriting.close()
            try? await Task.sleep(for: .milliseconds(10))
            serialPipe?.fileHandleForReading.readabilityHandler = nil
            let snapshot = serial.snapshot
            let confirmed = state == "stopped" || state == "absent"
            let evidence = WorkerTerminationEvidence(
                confirmed: confirmed, forced: usedForce, observedState: state,
                serialBytes: snapshot.data.count, serialDiscardedBytes: snapshot.discardedBytes)
            termination = evidence; phase = confirmed ? .stopped : .terminationUnknown
            if confirmed {
                _ = try? journal.append(kind: "stopped", payload: ["forced": "\(usedForce)"], durable: true)
                FaultPoints.hit("worker.stopped")
            } else {
                _ = try? journal.append(kind: "termination-unknown", payload: ["state": state], durable: true)
            }
            resolveStopWaiters(evidence)
            return evidence
        } catch {
            if let networkAttachment {
                _ = try? await networkAttachment.revoke()
                self.networkAttachment = nil; helperStatus = .stopped
            }
            try? serialPipe?.fileHandleForWriting.close()
            serialPipe?.fileHandleForReading.readabilityHandler = nil
            let snapshot = serial.snapshot
            let evidence = WorkerTerminationEvidence(
                confirmed: false, forced: usedForce, observedState: "unavailable",
                serialBytes: snapshot.data.count, serialDiscardedBytes: snapshot.discardedBytes)
            termination = evidence; phase = .terminationUnknown
            _ = try? journal.append(kind: "termination-unknown", payload: ["error": "\(error)"], durable: true)
            resolveStopWaiters(evidence)
            return evidence
        }
    }

    private func resolveStopWaiters(_ evidence: WorkerTerminationEvidence) {
        let waiters = stopWaiters
        stopWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume(returning: evidence) }
    }

    /// C09F1: a restarted manager rebuilt this run's network; the VM keeps
    /// running and its NIC moves to the new helper's packet endpoint. The
    /// worker owns `descriptor` from here on.
    public func reattachNetwork(descriptor: Int32) async throws {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard phase == .ready || phase == .degraded, let old = networkAttachment,
              let backend = backend as? any NetworkReattaching else {
            try? handle.close()
            throw WorkerError.backend("network reattach: the VM has no network to rebuild")
        }
        do { try await backend.reattachNetwork(fileHandle: handle) }
        catch { try? handle.close(); throw error }
        networkAttachment = WorkerNetworkAttachment(fileHandle: handle, activated: true)
        helperStatus = .ready
        _ = try? await old.revoke()
        _ = try? journal.append(kind: "network-reattached", payload: [:], durable: true)
        FaultPoints.hit("worker.network-reattached")
    }

    public func observation() -> WorkerObservation {
        let snapshot = serial.snapshot
        return WorkerObservation(
            phase: phase, profile: plan.profile, runId: bootstrap.runId,
            workerInstanceId: bootstrap.workerInstanceId,
            lastJournalSequence: journal.highWater, helperStatus: helperStatus,
            serialTail: snapshot.data, serialDiscardedBytes: snapshot.discardedBytes,
            termination: termination)
    }

    private func waitForPendingSerialData() async {
        for _ in 0..<20 {
            if !serial.snapshot.data.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func validate(bootstrap: WorkerBootstrap, plan: WorkerLaunchPlan) throws {
        let identity = try! NSRegularExpression(pattern: "^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$")
        func validID(_ value: String) -> Bool {
            identity.firstMatch(
                in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        guard bootstrap.schemaVersion == 1, bootstrap.type == "bootstrap",
              validID(bootstrap.vmId), validID(bootstrap.runId),
              validID(bootstrap.workerInstanceId), bootstrap.specGeneration > 0,
              bootstrap.protocolVersion.major == 1, bootstrap.protocolVersion.minor >= 2,
              bootstrap.deviceProfileMajor == 1,
              bootstrap.sandbox.mechanism == "seatbelt-per-run",
              Self.isLowerHex(bootstrap.sandbox.profileSHA256, count: 64) else {
            throw WorkerError.invalidBootstrap("identity or protocol")
        }
        guard Set(bootstrap.requiredFeatures).isSuperset(
                of: ["exec", "recovery", "execution-v1", "stream-v1"]),
              bootstrap.requiredFeatures.count == Set(bootstrap.requiredFeatures).count else {
            throw WorkerError.incompatible("required features")
        }
        let requiredRoles = ["bootstrap-manifest", "auth-secret", "control-listener",
                             "serial-output", "event-output", "execution-listener",
                             "stream-listener"]
        guard requiredRoles.allSatisfy({ bootstrap.descriptors[$0] != nil }),
              Set(bootstrap.descriptors.values).count == bootstrap.descriptors.count,
              bootstrap.descriptors.values.allSatisfy({ (3...1023).contains($0) }) else {
            throw WorkerError.invalidBootstrap("descriptor roles")
        }
        guard bootstrap.runtimeDigest == plan.runtimeDigest,
              bootstrap.runtimeDigest.hasPrefix("sha256:"),
              Self.isLowerHex(String(bootstrap.runtimeDigest.dropFirst(7)), count: 64) else {
            throw WorkerError.incompatible("runtime digest")
        }
        guard plan.runtimeProfile == plan.profile, plan.platform == "linux/arm64" else {
            throw WorkerError.incompatible("runtime profile or platform")
        }
        guard plan.deviceProfileMajor == bootstrap.deviceProfileMajor,
              plan.guestProtocolMinimum.major == 1,
              plan.guestProtocolMinimum.minor <= 0,
              plan.guestProtocolMaximum.major == 1,
              plan.guestProtocolMaximum.minor >= 0,
              plan.adapterCommit == "bc994b88df46207fad7775b0eabc51947e315881" else {
            throw WorkerError.incompatible("device, guest protocol, or adapter identity")
        }
    }

    private static func isLowerHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}
