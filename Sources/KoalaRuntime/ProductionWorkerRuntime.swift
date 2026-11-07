import KoalaSystem
import Foundation
import KoalaCore
import KoalaManager
import KoalaRuntimeBundle
import KoalaWorker
#if canImport(Security)
import Security
#endif

public actor ProductionWorkerRuntime: WorkerRuntimeManaging {
    private let configuration: ProductionWorkerRuntimeConfiguration
    private let resolver: any WorkerLaunchPlanResolving
    private let verifier: any WorkerExecutableVerifying
    private let identityReader: any WorkerProcessIdentityReading

    public init(
        configuration: ProductionWorkerRuntimeConfiguration,
        resolver: any WorkerLaunchPlanResolving,
        verifier: any WorkerExecutableVerifying = defaultWorkerExecutableVerifier(),
        identityReader: any WorkerProcessIdentityReading = defaultWorkerProcessIdentityReader()
    ) throws {
        guard configuration.runtimeRoot.path.hasPrefix("/"),
              configuration.executable.path.hasPrefix("/"),
              !configuration.codeIdentifier.isEmpty else {
            throw RuntimeProcessError.invalidConfiguration("absolute roots and code identity")
        }
        try RuntimeFiles.prepareRoot(configuration.runtimeRoot)
        self.configuration = configuration
        self.resolver = resolver
        self.verifier = verifier
        self.identityReader = identityReader
    }

    public func releaseRunScratch(runID: String) async {
        // L07G1: termination is confirmed, so nothing of the run may remain.
        if let layout = try? RuntimeLayout(root: configuration.runtimeRoot, runID: runID) {
            _ = try? Self.reapRunProcesses(layout)
        }
        await resolver.removeScratch(runID: runID)
    }

    public func reconcileScratch(keeping runIDs: Set<String>) async {
        await resolver.reconcileScratch(keeping: runIDs)
    }

    public func removeRunDirectory(runID: String) async -> Bool {
        RunDirectoryRemover.remove(root: configuration.runtimeRoot, runID: runID)
    }

    public func runDirectories() async -> [String] {
        RunDirectoryRemover.runIDs(root: configuration.runtimeRoot)
    }

    public func journalLocation(runID: String) async -> URL? {
        try? RuntimeLayout(root: configuration.runtimeRoot, runID: runID).journal
    }

    /// The inherited packet socket of a run with a network session (S01B2A).
    public static let networkPacketDescriptor: Int32 = 12

    public func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        let layout: RuntimeLayout
        let plan: WorkerLaunchPlan
        do {
            try verifier.verify(
                executable: configuration.executable,
                identifier: configuration.codeIdentifier)
            layout = try RuntimeLayout(root: configuration.runtimeRoot, runID: request.run.id)
            #if os(Linux)
            // L07D: Cloud Hypervisor and virtiofsd, pinned beside the worker.
            plan = try await resolver.resolve(request).withHypervisorTools(.capture(
                cloudHypervisor: configuration.cloudHypervisor, virtiofsd: configuration.virtiofsd,
                confine: configuration.koalaConfine, learning: configuration.workerSyscalls != nil,
                // L07F2: koala-net, the device, for a run with a network.
                networkDevice: request.network == nil ? nil : configuration.koalaNet))
            guard layout.longestHypervisorSocketPath <= 107 else {
                throw RuntimeProcessError.unsafeRuntimePath(
                    "Cloud Hypervisor sockets under \(layout.hypervisorDirectory.path) would exceed 108 bytes")
            }
            #else
            plan = try await resolver.resolve(request)
            #endif
            try RuntimeFiles.prepareNewRun(layout)
            #if os(Linux)
            let hypervisorParent = layout.hypervisorDirectory.deletingLastPathComponent()
            guard mkdir(hypervisorParent.path, 0o700) == 0 || errno == EEXIST,
                  mkdir(layout.hypervisorDirectory.path, 0o700) == 0 else {
                _ = rmdir(layout.directory.path)
                throw RuntimeProcessError.unsafeRuntimePath("create hypervisor directory errno \(errno)")
            }
            #endif
        } catch {
            throw WorkerLaunchFailure.definitelyNotStarted(Self.stableReason(error))
        }

        var spawned = false
        var sources: [Int32] = []
        defer { for descriptor in sources where descriptor >= 0 { close(descriptor) } }
        // The secret pipe's write end and encoded bundle; handed to the
        // writer after spawn, otherwise closed and zeroed here.
        var secretWrite: Int32 = -1
        var secretBundle: [UInt8] = []
        defer {
            if secretWrite >= 0 { close(secretWrite) }
            GuestSecretBundleCodec.zero(&secretBundle)
        }
        do {
            guard request.spec.generation > 0,
                  let generation = UInt64(exactly: request.spec.generation) else {
                throw RuntimeProcessError.invalidConfiguration("spec generation")
            }
            var descriptors = [
                "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
                "event-output": 6, "control-listener": 7, "disk-lease": 8,
                "execution-listener": 9, "stream-listener": 10,
            ]
            // Only a run whose spec names secrets has a secret descriptor.
            var secretRead: Int32 = -1
            if let material = request.secrets, !material.isEmpty {
                secretBundle = try GuestSecretBundleCodec.encode(
                    material, binding: GuestSecretBinding(
                        vmID: request.vm.id, runID: request.run.id, specGeneration: generation))
                var ends: [Int32] = [-1, -1]
                guard pipe(&ends) == 0 else {
                    throw RuntimeProcessError.process("create secret pipe")
                }
                sources.append(ends[0]); secretWrite = ends[1]
                guard fcntl(ends[0], F_SETFD, FD_CLOEXEC) == 0,
                      fcntl(ends[1], F_SETFD, FD_CLOEXEC) == 0,
                      Self.setPipeNoSigPipe(ends[1]) else {
                    throw RuntimeProcessError.process("configure secret pipe")
                }
                secretRead = ends[0]
                descriptors["secret-input"] = Int(GuestSecretInput.descriptor)
            }
            // S01B2A: the run's packet endpoint is its only network authority.
            if request.network != nil {
                descriptors["network-packet"] = Int(Self.networkPacketDescriptor)
            }
            // The per-run profile names only this run's resources and grants:
            // Seatbelt on macOS, Landlock and seccomp on Linux (L07C).
            #if os(Linux)
            let profile = try WorkerConfinementProfile.make(
                executable: configuration.executable, plan: plan,
                runDirectory: layout.directory, shares: request.shareGrants,
                hypervisorDirectory: layout.hypervisorDirectory, syscalls: configuration.workerSyscalls)
            #else
            let profile = try WorkerSandboxProfile.make(
                executable: configuration.executable, plan: plan,
                runDirectory: layout.directory, shares: request.shareGrants)
            #endif
            let profileDigest = try profile.write(to: layout.sandboxProfile)
            guard mkdir(layout.temporaryDirectory.path, 0o700) == 0 else {
                throw RuntimeProcessError.process("create worker temporary directory")
            }
            let bootstrap = WorkerBootstrap(
                vmId: request.vm.id, runId: request.run.id,
                workerInstanceId: request.run.ownerInstanceID,
                specGeneration: generation, runtimeDigest: request.spec.runtimeDigest,
                descriptors: descriptors, sandboxProfileSHA256: profileDigest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var planData = try encoder.encode(plan); planData.append(0x0a)
            var bootstrapData = try encoder.encode(bootstrap); bootstrapData.append(0x0a)
            var secret = Data(count: 32)
            #if canImport(Security)
            let randomStatus = secret.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
            }
            let random = randomStatus == errSecSuccess
            #else
            let random = secret.withUnsafeMutableBytes { secureRandom($0) }
            #endif
            guard random else {
                throw RuntimeProcessError.process("secure random unavailable")
            }
            try RuntimeFiles.writeNew(planData, to: layout.plan)
            try RuntimeFiles.writeNew(bootstrapData, to: layout.bootstrap)
            try RuntimeFiles.writeNew(secret, to: layout.secret)

            let bootstrapFD = try RuntimeFiles.openPrivate(layout.bootstrap, flags: O_RDONLY)
            let secretFD = try RuntimeFiles.openPrivate(layout.secret, flags: O_RDONLY)
            let serialFD = try RuntimeFiles.createEmpty(layout.serial)
            let journalFD = try RuntimeFiles.createEmpty(layout.journal)
            let leaseFD = try RuntimeFiles.createEmpty(layout.lease)
            let standardErrorFD = try RuntimeFiles.createEmpty(layout.workerStandardError)
            sources.append(contentsOf: [
                bootstrapFD, secretFD, serialFD, journalFD, leaseFD, standardErrorFD,
            ])
            guard flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else {
                throw RuntimeProcessError.process("new lease unavailable")
            }
            let listener = try WorkerControlServer.makeOwnerOnlyListener(at: layout.socket)
            sources.append(listener)
            let executionListener = try WorkerControlServer.makeOwnerOnlyListener(
                at: layout.executionSocket)
            sources.append(executionListener)
            let streamListener = try WorkerControlServer.makeOwnerOnlyListener(
                at: layout.streamSocket)
            sources.append(streamListener)
            let inheritedSources = try [
                bootstrapFD, secretFD, serialFD, journalFD, listener, leaseFD,
                executionListener, streamListener,
            ].map { try RuntimeFiles.duplicate($0) }
            sources.append(contentsOf: inheritedSources)
            let inheritedStandardError = try RuntimeFiles.duplicate(standardErrorFD)
            sources.append(inheritedStandardError)
            var mapping: [(Int32, Int32)] = [
                (inheritedStandardError, 2),
                (inheritedSources[0], 3), (inheritedSources[1], 4),
                (inheritedSources[2], 5), (inheritedSources[3], 6),
                (inheritedSources[4], 7), (inheritedSources[5], 8),
                (inheritedSources[6], 9),
                (inheritedSources[7], 10),
            ]
            if secretRead >= 0 {
                let inheritedSecret = try RuntimeFiles.duplicate(secretRead)
                sources.append(inheritedSecret)
                mapping.append((inheritedSecret, GuestSecretInput.descriptor))
            }
            if let network = request.network {
                let inheritedPacket = try RuntimeFiles.duplicate(network.packet.fileDescriptor)
                sources.append(inheritedPacket)
                mapping.append((inheritedPacket, Self.networkPacketDescriptor))
            }
            // S04A2A: a test build's worker reads its fault file in its run
            // directory (its sandbox allows nothing else), with any `worker.`
            // point armed in the manager's handed over.
            var faultEnvironment: [String] = []
#if KOALA_FAULT_POINTS
            faultEnvironment.append("KOALA_FAULT_FILE=" + FaultPoints.handOver(
                prefix: "worker.", to: layout.directory.path))
#endif
            #if os(Linux)
            // L07C: the profile is applied in the child before it execs the
            // worker, and the manager then checks that it holds.
            // L07E3: koala-confine applies the profile, then stays as the
            // worker's parent and supervises its Unix connects. The PID kept
            // is koala-confine's: signals reach the worker through it, and the
            // worker dies with it; it outlives a manager restart (C09).
            guard let tools = plan.hypervisorTools else {
                throw RuntimeProcessError.invalidConfiguration("the plan names no hypervisor")
            }
            try tools.verify()
            // L10B: where the package's koala-confine is the namespaces' route,
            // it starts the worker (the profile asks for namespaces exactly
            // then); the VM's own processes still start through the run's copy.
            let confine = Namespaces.gateway ?? tools.confinePath
            let pid = try Self.spawnSupervisedWorker(
                confine: URL(fileURLWithPath: confine), profile: layout.sandboxProfile,
                executable: configuration.executable,
                arguments: ["worker", "--run-dir", layout.directory.path],
                descriptors: mapping, temporaryDirectory: layout.temporaryDirectory,
                extraEnvironment: faultEnvironment)
            spawned = true
            guard Self.supervisedWorkerIsConfined(supervisor: pid, executable: configuration.executable) else {
                kill(pid, SIGKILL)
                throw RuntimeProcessError.process("the worker is not confined")
            }
            #else
            // sandbox-exec applies the profile, then execs the worker in place,
            // so the PID, descriptors and ownership are the worker's own.
            let pid = try Self.spawn(
                executable: Self.sandboxExec,
                arguments: [
                    "-f", layout.sandboxProfile.path, configuration.executable.path,
                    "worker", "--run-dir", layout.directory.path,
                ],
                descriptors: mapping, temporaryDirectory: layout.temporaryDirectory,
                extraEnvironment: faultEnvironment)
            spawned = true
            #endif
            if secretWrite >= 0 {
                // The worker holds the read end now; the parent's copies are
                // closed by `sources` when launch returns.
                GuestSecretWriter.start(
                    descriptor: secretWrite, bytes: secretBundle,
                    delay: configuration.secretDeliveryDelay,
                    deadline: configuration.secretDeliveryDeadline)
                secretWrite = -1
                GuestSecretBundleCodec.zero(&secretBundle)
            }
            Self.reapEventually(pid)
            guard let processStartIdentity = try identityReader.identity(pid: pid) else {
                throw RuntimeProcessError.process("spawned process disappeared")
            }
            try RuntimeFiles.replace(RuntimeProcessRecord(
                runID: request.run.id,
                workerInstanceID: request.run.ownerInstanceID,
                pid: pid, processStartIdentity: processStartIdentity), at: layout.process)
            return ManagedWorkerHandle(
                runID: request.run.id,
                workerInstanceID: request.run.ownerInstanceID,
                pid: pid, processStartIdentity: processStartIdentity,
                controlSocket: layout.socket, journal: layout.journal,
                reconnectSecret: secret, executionSocket: layout.executionSocket,
                streamSocket: layout.streamSocket)
        } catch {
            if spawned {
                throw WorkerLaunchFailure.outcomeUnknown(Self.stableReason(error))
            }
            Self.removeUnlaunched(layout)
            throw WorkerLaunchFailure.definitelyNotStarted(Self.stableReason(error))
        }
    }

    public func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        do {
            let layout = try RuntimeLayout(
                root: configuration.runtimeRoot, runID: recovery.run.id)
            // S04A1: a run whose worker identity was never bound, and which
            // has no directory, was never launched. A bound run without its
            // directory stays uncertain while its worker lives: something
            // outside Koala removed it.
            if RuntimeFiles.runNeverLaunched(layout) {
                if recovery.run.ownerPID == nil, recovery.run.ownerStartIdentity == nil {
                    return Self.confirmedAbsent(layout, evidence: RuntimeFiles.canonicalEvidence(
                        source: "run-directory-absent", runID: recovery.run.id))
                }
                return try locateWithoutDirectory(recovery, layout: layout)
            }
            try RuntimeFiles.ensureExistingRun(layout)
            guard try RuntimeFiles.regularFileExists(layout.process) else {
                if try Self.leaseState(layout.lease) == .available {
                    return Self.confirmedAbsent(layout, evidence: RuntimeFiles.canonicalEvidence(
                        source: "spawn-record-absent-lease-available",
                        runID: recovery.run.id))
                }
                return .uncertain("spawn record absent while runtime lease remains held")
            }
            let record = try RuntimeFiles.decode(
                RuntimeProcessRecord.self, from: layout.process, limit: 16 << 10)
            // S04A1: a manager that stopped between launching the worker and
            // binding its identity left the run unbound. The spawn record,
            // written by this runtime for this run and worker instance, names
            // the process; recovery binds it, and the worker's authenticated
            // control channel still has to answer.
            let unbound = recovery.run.ownerPID == nil && recovery.run.ownerStartIdentity == nil
            guard record.schemaVersion == 1,
                  record.runID == recovery.run.id,
                  record.workerInstanceID == recovery.run.ownerInstanceID,
                  record.pid > 0,
                  unbound || (record.processStartIdentity == recovery.run.ownerStartIdentity
                              && record.pid == recovery.run.ownerPID) else {
                return .uncertain("runtime process record mismatch")
            }
            let current = try identityReader.identity(pid: record.pid)
            let lease = try Self.leaseState(layout.lease)
            if current == record.processStartIdentity {
                guard lease == .held else {
                    return .uncertain("live process does not hold runtime lease")
                }
                let secret = try RuntimeFiles.read(layout.secret, limit: 128)
                guard secret.count == 32 else {
                    return .uncertain("runtime credential length")
                }
                return .found(ManagedWorkerHandle(
                    runID: record.runID, workerInstanceID: record.workerInstanceID,
                    pid: record.pid, processStartIdentity: record.processStartIdentity,
                    controlSocket: layout.socket, journal: layout.journal,
                    reconnectSecret: secret, executionSocket: layout.executionSocket,
                    streamSocket: layout.streamSocket))
            }
            if lease == .available {
                return Self.confirmedAbsent(layout, evidence: RuntimeFiles.canonicalEvidence(
                    source: "process-and-lease-absent", runID: record.runID))
            }
            return .uncertain("recorded process absent but runtime lease remains held")
        } catch {
            return .uncertain(Self.stableReason(error))
        }
    }

    /// L17: a bound run whose directory is gone. On Linux a logout without
    /// linger removes `/run/user/UID`, the runtime root's parent, with every
    /// process of the user's manager. The bound worker's recorded start
    /// identity is then the evidence: no process has it, so the worker is
    /// gone; its hypervisor and `virtiofsd` are reaped by name as after a
    /// killed worker. A live worker, or an identity that cannot be read,
    /// stays uncertain. macOS keeps S04A1's rule: its root survives logout.
    private func locateWithoutDirectory(
        _ recovery: RecoveryRunSnapshot, layout: RuntimeLayout
    ) throws -> WorkerLookupResult {
        #if os(Linux)
        guard let pid = recovery.run.ownerPID, let start = recovery.run.ownerStartIdentity else {
            return .uncertain("run directory absent for a partly bound run")
        }
        guard try identityReader.identity(pid: pid) != start else {
            return .uncertain("run directory absent while its worker lives")
        }
        return Self.confirmedAbsent(layout, evidence: RuntimeFiles.canonicalEvidence(
            source: "run-directory-and-worker-absent", runID: recovery.run.id))
        #else
        return .uncertain("run directory absent for a bound run")
        #endif
    }

    /// L07G1: a worker is confirmed absent only once nothing of its run is
    /// left: on Linux its hypervisor, `virtiofsd` and network device outlive
    /// a killed worker (on macOS VZ's process ends with it), so they are
    /// reaped first. A run process that cannot be reaped leaves it uncertain.
    static func confirmedAbsent(_ layout: RuntimeLayout, evidence: Data) -> WorkerLookupResult {
        do {
            try reapRunProcesses(layout)
        } catch {
            return .uncertain("run processes remain: \(stableReason(error))")
        }
        return .confirmedAbsent(evidence: evidence)
    }

    /// Kills every process of this user that names the run's hypervisor
    /// directory (Cloud Hypervisor's API socket, virtiofsd's socket).
    static func reapRunProcesses(_ layout: RuntimeLayout) throws {
        #if os(Linux)
        _ = try reapProcesses(naming: layout.hypervisorDirectory.path + "/")
        #endif
    }

    public func inspect(runID: String) throws -> RuntimeProcessRecord {
        let layout = try RuntimeLayout(root: configuration.runtimeRoot, runID: runID)
        try RuntimeFiles.ensureExistingRun(layout)
        return try RuntimeFiles.decode(
            RuntimeProcessRecord.self, from: layout.process, limit: 16 << 10)
    }

    private enum LeaseState { case held, available }

    private static func leaseState(_ url: URL) throws -> LeaseState {
        let descriptor = try RuntimeFiles.openPrivate(url, flags: O_RDWR)
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return .available
        }
        if errno == EWOULDBLOCK { return .held }
        throw RuntimeProcessError.process("lease probe errno \(errno)")
    }

    static let sandboxExec = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    /// Darwin: `F_SETNOSIGPIPE` on the secret pipe's write end. Linux has no
    /// per-pipe form; every Koala executable ignores `SIGPIPE` there (L01C4).
    private static func setPipeNoSigPipe(_ descriptor: Int32) -> Bool {
        #if canImport(Darwin)
        fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0
        #else
        true
        #endif
    }

    static func spawn(
        executable: URL, arguments: [String], descriptors: [(Int32, Int32)],
        temporaryDirectory: URL, extraEnvironment: [String] = []
    ) throws -> Int32 {
        #if !canImport(Darwin)
        // L01C2: no worker confinement on Linux yet (L04): nothing is spawned,
        // and the run is definitely not started, as after a failed spawn.
        throw RuntimeProcessError.process(workerConfinementUnavailable)
        #else
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0,
              posix_spawnattr_init(&attributes) == 0 else {
            throw RuntimeProcessError.process("initialize spawn")
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        for (source, target) in descriptors {
            let result = posix_spawn_file_actions_adddup2(&actions, source, target)
            guard result == 0 else {
                throw RuntimeProcessError.process("map descriptor status \(result)")
            }
        }
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0 else {
            throw RuntimeProcessError.process("configure spawn flags")
        }
        let values = [executable.path] + arguments
        let environment = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR=\(temporaryDirectory.path)/",
        ] + extraEnvironment
        var pid: pid_t = 0
        let status = withCStringArray(values) { argv in
            withCStringArray(environment) { envp in
                posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else {
            throw RuntimeProcessError.process("posix_spawn status \(status)")
        }
        return pid
        #endif
    }

    #if os(Linux)
    /// L07E3: koala-confine with the worker's descriptors mapped and every
    /// other descriptor closed, the same environment `spawn` gives on macOS,
    /// and the worker as its program. koala-confine refuses (exit 70) without
    /// running the worker if any confinement step fails. The plain `spawn`
    /// stays refused on Linux, so nothing starts a worker unconfined.
    static func spawnSupervisedWorker(
        confine: URL, profile: URL, executable: URL, arguments: [String], descriptors: [(Int32, Int32)],
        temporaryDirectory: URL, extraEnvironment: [String]
    ) throws -> Int32 {
        let values = [confine.path, "--profile", profile.path, "--", executable.path] + arguments
        let environment = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR=\(temporaryDirectory.path)/",
        ] + extraEnvironment
        var argv = values.map { strdup($0) }; argv.append(nil)
        var envp = environment.map { strdup($0) }; envp.append(nil)
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let status = spawnMapped(confine.path, argv, envp,
                                 map: descriptors.map { (source: $0.0, target: $0.1) }, pid: &pid)
        guard status == 0 else {
            throw RuntimeProcessError.process("confined spawn failed: \(String(cString: strerror(status)))")
        }
        return pid
    }

    /// Whether the supervisor's child runs `executable` (so it is past the
    /// exec, and koala-confine installed the filter before it) with
    /// no_new_privs and Koala's filter on top of this process's, within five
    /// seconds. A child still running koala-confine, such as its own probe
    /// of an ancestor's listener, never counts. L09F2: in its own namespaces
    /// the worker is the supervisor's grandchild (an inner koala-confine
    /// supervises it there), so grandchildren count too.
    static func supervisedWorkerIsConfined(supervisor: Int32, executable: URL) -> Bool {
        guard let own = confinementStatus(pid: 0) else { return false }
        let expected = executable.resolvingSymlinksInPath().path
        func children(of pid: Int32) -> [Int32] {
            let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task")) ?? []
            return tasks.flatMap { task in
                ((try? String(contentsOfFile: "/proc/\(pid)/task/\(task)/children", encoding: .utf8)) ?? "")
                    .split(separator: " ").compactMap { Int32($0) }
            }
        }
        for _ in 0..<500 {
            let direct = children(of: supervisor)
            for worker in direct + direct.flatMap(children(of:)) {
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(worker)/exe")) == expected,
                      let status = confinementStatus(pid: worker),
                      status.noNewPrivs, status.seccompFilters > own.seccompFilters else { continue }
                return true
            }
            if kill(supervisor, 0) != 0 { return false }
            usleep(10_000)
        }
        return false
    }
    #endif

    private static func withCStringArray<T>(
        _ values: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
    ) rethrows -> T {
        var pointers = values.map { strdup($0) }
        pointers.append(nil)
        defer { for pointer in pointers where pointer != nil { free(pointer) } }
        return try pointers.withUnsafeMutableBufferPointer { buffer in
            try body(buffer.baseAddress!)
        }
    }

    private nonisolated static func reapEventually(_ pid: pid_t) {
        Task.detached(priority: .utility) {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        }
    }

    static func stableReason(_ error: Error) -> String {
        switch error {
        case let value as RuntimeProcessError: value.description
        case let value as WorkerError: value.description
        // C35 (#320): a runtime file that fails its check says so; C36 (#398):
        // `koala system install` checks the runtime and pulls a damaged one
        // again.
        case RuntimeBundleError.corrupt:
            "a file of the VM's runtime is damaged (it no longer matches its digest); nothing was started. " +
            "Fix: koala system install"
        case RuntimeBundleError.notFound:
            "the VM's runtime isn't in koala's store; nothing was started"
        case RuntimeBundleError.untrusted:
            "the VM's runtime isn't signed by a key koala trusts; nothing was started"
        case RuntimeBundleError.incompatible(let reason):
            "the VM's runtime doesn't fit this koala (\(reason.rawValue)); nothing was started"
        default: "runtime operation failed"
        }
    }

    private static func removeUnlaunched(_ layout: RuntimeLayout) {
        for url in [layout.socket, layout.executionSocket, layout.streamSocket, layout.process,
                    layout.lease, layout.journal,
                    layout.serial, layout.secret, layout.bootstrap, layout.plan] {
            _ = unlink(url.path)
        }
        _ = rmdir(layout.directory.path)
        _ = rmdir(layout.hypervisorDirectory.path)
    }
}

/// Writes an encoded secret bundle to the worker's pipe off the lifecycle
/// actor: nonblocking, within a deadline, then closes and zeroes. A partial
/// write leaves the worker a truncated bundle, which it rejects.
enum GuestSecretWriter {
    static func start(descriptor: Int32, bytes: [UInt8], delay: Duration, deadline: Duration) {
        let box = SecretBytes(bytes)
        Thread.detachNewThread {
            defer { close(descriptor); box.clear() }
            if delay > .zero {
                Thread.sleep(forTimeInterval: Double(delay.components.seconds)
                    + Double(delay.components.attoseconds) / 1e18)
            }
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return }
            let clock = ContinuousClock()
            let end = clock.now + deadline
            var offset = 0
            while offset < box.count {
                let remaining = end - clock.now
                guard remaining > .zero else { return }
                var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&request, 1, Int32(min(remaining.components.seconds * 1000 + 1, 1_000)))
                if ready < 0, errno == EINTR { continue }
                guard ready >= 0 else { return }
                if ready == 0 { continue }
                guard request.revents & Int16(POLLOUT) != 0 else { return }
                let written = box.write(descriptor, from: offset)
                if written < 0, errno == EAGAIN || errno == EINTR { continue }
                guard written > 0 else { return }
                offset += written
            }
        }
    }

    private final class SecretBytes: @unchecked Sendable {
        private var bytes: [UInt8]
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        var count: Int { bytes.count }
        func write(_ descriptor: Int32, from offset: Int) -> Int {
            bytes.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
        }
        func clear() { GuestSecretBundleCodec.zero(&bytes) }
    }
}
