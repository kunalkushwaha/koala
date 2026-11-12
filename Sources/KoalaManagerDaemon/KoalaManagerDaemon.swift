import KoalaSystem
import Foundation
import KoalaAPI
import KoalaClient
import KoalaConfiguration
import KoalaCore
import KoalaExecution
import KoalaImage
import KoalaJobs
import KoalaLogs
import KoalaManager
import KoalaNetwork
import KoalaResources
import KoalaRuntime
import KoalaRuntimeBundle
import KoalaRuntimeUpdate
import KoalaSecrets
import KoalaStorage
import KoalaTransfer
import KoalaWorker

// `koala-manager` (C11): one process composing every manager service behind
// the public API on the user-private socket. The same signed executable is
// the per-VM worker (`koala-manager worker --run-dir PATH`).

func log(_ message: String) {
    ManagerLog.write(message)  // C38: each line carries its UTC time
}

struct Manager {
    let configuration: DaemonConfiguration
    /// `--config`'s path (L08F1: its directory is private, for shares).
    let configFile: String
    let executable: URL

    /// The host's resource sampler: Mach and statfs on macOS; /proc, cgroup
    /// v2, PSI and statfs on Linux (L06B).
    static func hostSampler() -> any HostResourceSampling {
        #if canImport(Darwin)
        DarwinResourceSampler()
        #else
        LinuxResourceSampler()
        #endif
    }

    func run() async throws -> Never {
        let c = configuration
        let url = { (path: String) in URL(fileURLWithPath: path, isDirectory: true) }
        for path in [c.storageRoot, c.runtimeRoot, c.artifactRoot, c.scratchRoot] {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        // State first: the store takes the exclusive manager lock.
        let state = try StateStore(root: url(c.stateRoot), managerID: "koala-manager")
        let storage = try DiskStorageService(root: url(c.storageRoot), state: state)

        // Images.
        #if canImport(Darwin)
        let credentials = CredentialUploadService(store: KeychainCredentialStore())
        #else
        // L06D1: the configured store; without one, logins refuse (L01C5).
        let credentials = CredentialUploadService(store: c.secrets.map {
            ItemRegistryCredentialStore(items: $0.items(namespace: ItemRegistryCredentialStore.namespace)) as any RegistryCredentialStore
        } ?? UnavailableRegistryCredentialStore())
        #endif
        let content = try ContentStore(root: url(c.artifactRoot), state: state)
        let preparation = try ImagePreparationService(
            imageRoot: url(c.artifactRoot), state: state, content: content,
            extractorExecutable: URL(fileURLWithPath: c.imageExtractor), extractorIdentifier: c.imageExtractorIdentifier)
        let images = ImagePullService(
            http: RegistryHTTPClient(pinnedLeafSHA256: c.registryLeafSHA256), content: content, credentials: credentials,
            preparer: preparation)

        // Runtime artifacts, trusted only through configured keys (R01).
        var keys: [String: Data] = [:]
        for (id, value) in c.runtimeTrustKeys {
            guard let key = Data(base64Encoded: value) else {
                throw DaemonError.configuration("trust key \(id)")
            }
            keys[id] = key
        }
        let trust = try RuntimeTrustStore(keys: keys)
        // C26 (#309): starts reuse a runtime's earlier verification.
        let bundles = try RuntimeBundleStore(
            root: url(c.artifactRoot), trustStore: trust, remembersVerification: true)
        let catalogs = try CatalogEntryStore(root: url(c.artifactRoot), trustStore: trust)
        let fullCapabilities = RuntimeHostCapabilities(
            profileFamily: .full,
            additionalArtifactRoles: ["control-base-filesystem", "control-writable-template"])
        let planResolver = try RuntimeBundleLaunchPlanResolver(
            state: state, bundles: bundles, storage: storage,
            policies: [
                "lean": RuntimeResolverProfilePolicy(
                    profile: .lean, capabilities: RuntimeHostCapabilities(profileFamily: .lean),
                    bootTimeoutSeconds: 30),
                "full": RuntimeResolverProfilePolicy(
                    profile: .full, capabilities: fullCapabilities, bootTimeoutSeconds: 120),
            ],
            scratchRoot: url(c.scratchRoot), preparedImageRoot: url(c.artifactRoot))
        let runtime = try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: url(c.runtimeRoot), executable: executable,
                codeIdentifier: c.workerCodeIdentifier),
            resolver: planResolver)

        // Resources, lifecycle, executions.
        let responder = LifecyclePressureResponder()
        let admission = try ResourceAdmissionController(
            store: state, root: url(c.storageRoot), sampler: Self.hostSampler(),
            responder: responder, budget: .production)
        let metadata = ContentStoreImageProcessMetadataProvider(content: content, preparer: preparation)
        let cleanup = JobCleanupCoordinator(store: state, storage: storage)
        #if canImport(Darwin)
        let named = NamedSecretService(store: KeychainNamedSecretStore())
        #else
        // L06D1: the configured store; without one, secrets refuse (L01C5).
        let named = NamedSecretService(store: c.secrets.map {
            ItemNamedSecretStore(items: $0.items(namespace: ItemNamedSecretStore.namespace)) as any NamedSecretStoring
        } ?? UnavailableNamedSecretStore())
        #endif
        // S01B2A: dedicated per-run network sessions, owned by the manager.
        let networkDiagnostics = url(c.stateRoot).appendingPathComponent("network-diagnostics")
        // S01C1: sessions activate against the monitored host routes. A
        // failed initial scan starts uncertain, so sessions stay suspended
        // until a complete snapshot exists.
        var initialRouteFailure: String?
        let initialRoutes: HostRouteClassification
        // L06E: the same on Linux (rtnetlink), where L01C5 held routes uncertain.
        do { initialRoutes = try HostRouteScanner.classify() } catch {
            initialRoutes = HostRouteClassifier.classify(interfaces: HostRouteScanner.interfaces(), routes: [])
            initialRouteFailure = "initial route scan failed: \(error)"
        }
        // C47 (#421): before any session opens, the helper stderr files kept
        // from failed sessions expire with the logs; while the manager runs,
        // the provider sweeps them hourly as sessions open (#454 review, N1).
        let diagnosticsHours = try c.logPolicy().completedRetention / 3_600
        let expiredDiagnostics = DedicatedNetworkSessionProvider.removeExpiredDiagnostics(
            in: networkDiagnostics, olderThan: Date().addingTimeInterval(-diagnosticsHours * 3_600))
        if expiredDiagnostics > 0 {
            log("removed \(expiredDiagnostics) network diagnostics files older than \(Int(diagnosticsHours)) h")
        }
        let brokerRoot = url(c.stateRoot).appendingPathComponent("broker")
        let network = try DaemonNetworkSessions(
            helper: c.networkHelper.map { URL(fileURLWithPath: $0) }, diagnosticsRoot: networkDiagnostics,
            routes: HostRouteRevisions(initial: initialRoutes).current,
            broker: c.brokerHelper.map {
                BrokerHostConfiguration(
                    helper: $0, policies: brokerRoot.appendingPathComponent("policies").path,
                    audit: brokerRoot.appendingPathComponent("audit.jsonl").path,
                    diagnostics: brokerRoot.appendingPathComponent("broker.stderr.log").path,
                    credentialRoot: c.brokerCredentials?.root, credentialKey: c.brokerCredentials?.key,
                    helperIdentifier: c.brokerHelperIdentifier)
            }, helperIdentifier: c.networkHelperIdentifier)
        if c.brokerHelper != nil {
            try FileManager.default.createDirectory(
                at: brokerRoot.appendingPathComponent("policies"), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        await network.expireDiagnostics(after: diagnosticsHours * 3_600)
        if c.networkHelper == nil { log("no network helper configured: VMs boot without a NIC") }
        let routeMonitor = HostRouteMonitor(initial: initialRoutes) { event in
            switch event {
            case .uncertain(let reason): log("host routes uncertain (\(reason)): sessions suspended")
            case .snapshot(let snapshot):
                log("host routes revision \(snapshot.routeRevision): \(snapshot.prohibitedPrefixes.count) prohibited, \(snapshot.hostPrefixes.count) host")
            }
            await network.routeEvent(event)
        }
        if c.networkHelper != nil {
            try await routeMonitor.start(log: { log($0) })
            log("host routes revision 1: \(initialRoutes.prohibitedPrefixes.joined(separator: ",")); host \(initialRoutes.hostPrefixes.joined(separator: ",")); vpn [\(initialRoutes.vpnInterfaces.joined(separator: ","))]")
            if let initialRouteFailure { await network.routeEvent(.uncertain(initialRouteFailure)); await routeMonitor.rescanNow() }
        }
        let lifecycle = LifecycleManager(
            store: state, admission: admission, runtime: runtime,
            primary: PrimaryExecutionCoordinator(
                store: state, metadata: metadata,
                brokerEnvironment: { runID in await network.brokerEnvironment(runID: runID) }),
            cleanup: cleanup,
            secrets: NamedGuestSecretResolver { name in
                do { return try await named.load(name: name).value } catch NamedSecretError.approvalPending {
                    throw ManagerError.grantRequired(
                        "secret \(name) is waiting for Keychain approval: approve the macOS prompt, then start again")
                }
            },
            network: network)
        responder.install(lifecycle)
        let enforcer = ExecutionEnforcer(store: state, lifecycle: lifecycle)

        // Jobs and VMs share the artifact steps; resolvers per mode family.
        var status = stat()
        guard lstat(c.storageRoot, &status) == 0 else { throw DaemonError.configuration("storage root") }
        let koalaRoots = c.privateRoots(configFile: configFile).map(url)
        func resolver(_ modes: Set<VMConfigurationMode>) throws -> CompositeArtifactResolver {
            CompositeArtifactResolver(
                oci: c.defaultRuntimeDigests.isEmpty ? nil : try OCIProductionJobArtifactResolver(
                    state: state, images: images, bundles: bundles,
                    defaultRuntimeDigests: c.defaultRuntimeDigests,
                    storageRoot: url(c.storageRoot), modes: modes, report: { log($0) }),
                catalog: c.catalogDigests.isEmpty ? nil : try CatalogProductionJobArtifactResolver(
                    state: state, catalogs: catalogs, bundles: bundles,
                    catalogDigests: c.catalogDigests,
                    runtimeDigestsByFamily: c.runtimeDigestsByFamily,
                    storageRoot: url(c.storageRoot), modes: modes))
        }
        func components(_ modes: Set<VMConfigurationMode>) throws -> LocalProductionJobComponents {
            LocalProductionJobComponents(
                state: state, artifacts: try resolver(modes), admission: admission,
                storage: storage, lifecycle: lifecycle, executionEnforcer: enforcer,
                cleanup: cleanup, budget: .production, koalaRoots: koalaRoots)
        }
        let coordinator = JobOrchestrationCoordinator(
            store: state, backend: ProductionJobBackend(store: state, components: try components([.job])))
        let operations = OperationService(store: state, cancellationObserver: coordinator)
        let jobs = JobService(store: state, coordinator: coordinator)
        let executions = ExecutionService(
            store: state, lifecycle: lifecycle, metadata: metadata, enforcer: enforcer,
            brokerEnvironment: { runID in await network.brokerEnvironment(runID: runID) },
            cancelPendingJob: { executionID in
                guard let intent = try await state.jobIntent(executionID: executionID),
                      intent.state != "done" else { return nil }
                let receipt = try await operations.cancel(id: intent.identity.operationID)
                return ExecutionCancellationReceipt(
                    operationId: receipt.operation.operationId, executionId: executionID,
                    reason: "cancelled before it started", state: receipt.operation.state,
                    replayed: false)
            },
            pendingJob: { executionID in
                guard let intent = try await state.jobIntent(executionID: executionID) else { return nil }
                let job = try await state.operation(id: intent.identity.operationID)
                let ended = [.failed, .cancelled, .succeeded].contains(job.state)
                return JobExecutionStand(
                    vmID: intent.identity.vmID, runID: intent.identity.runID,
                    operationID: intent.identity.executionOperationID,
                    state: ended ? (job.state == .cancelled ? "cancelled" : "failed") : "pending",
                    reason: ended ? job.errorCode ?? "JOB_ENDED" : nil, finishedAt: ended ? job.completedAt : nil)
            },
            report: { log($0) })
        let definitions = VMDefinitionService(
            state: state, operations: operations,
            components: try components([.environment, .service]), cleanup: cleanup,
            diagnostics: { log($0) },
            networkPresence: { await network.hasSession(runID: $0) },
            usage: DaemonUsageSampler(
                state: state, storage: storage, network: network,
                runtime: ProductionRuntimeInspector(runtimeRoot: url(c.runtimeRoot))))
        let vmLifecycle = try VMLifecycleService(
            state: state, operations: operations, lifecycle: lifecycle, budget: .production,
            storageRoot: url(c.storageRoot), diagnostics: { log($0) })
        let transfers = FileTransferServer(
            store: state, channels: WorkerTransferChannelOpener.lifecycle(lifecycle))
        let runtimeUpdates = RuntimeUpdateService(
            state: state, bundles: bundles,
            capabilities: RuntimeHostCapabilityCatalog(values: [
                "lean": RuntimeHostCapabilities(profileFamily: .lean), "full": fullCapabilities,
            ]))

        // Recovery, in a fixed order, before anything is served.
        try await storage.reconcile()
        // The log spool recovers its files before any producer runs (W08A3).
        let (spool, logRecovery) = try await LogSpool.open(
            directory: url(c.stateRoot).appendingPathComponent("logs", isDirectory: true),
            index: state, policy: try c.logPolicy())
        log("log spool recovered: \(logRecovery)")
        await network.setAudit { event in _ = try? await spool.audit(event) }
        let recovered = await lifecycle.recover()
        log("recovered \(recovered.count) live runs")
        // C46 (#422): executions earlier managers left open in ended runs.
        do {
            let closed = try await lifecycle.closeExecutionsOfEndedRuns()
            if closed > 0 { log("closed \(closed) executions of ended runs as lost") }
        } catch { log("closing executions of ended runs failed: \(error)") }
        _ = try await transfers.recover()
        // S04A2B1: image work a crash interrupted, before any pull can start.
        let swept = try await content.recover() + preparation.recover()
        let interruptedImages = try await ImageControlRoutes.recover(operations: operations, state: state)
        log("image recovery: \(swept) staging entries removed, \(interruptedImages) operations interrupted")
        _ = await runtimeUpdates.recover(now: Date())
        try await enforcer.start()
        try await cleanup.start()
        try await definitions.recover()
        try await vmLifecycle.recover()
        try await coordinator.start()

        let routes: [APIRoute] = BrokerRoutes.make(broker: network.broker)
            + VMRoutes.make(service: definitions, lifecycle: vmLifecycle)
            + JobRoutes.routes(service: jobs)
            + ExecutionRoutes.make(service: executions)
            + transfers.routes
            + VolumeRoutes.make(storage: storage, operations: operations)
            + ImageControlRoutes.make(uploads: credentials, images: images, operations: operations,
                                      preparation: preparation)
            + NamedSecretRoutes.make(service: named)
            + RuntimeUpdateRoutes.make(service: runtimeUpdates)
            + LogRoutes.make(service: LogsService(store: state, spool: spool))
            + EventRoutes.make(service: EventsService(store: state))
        // W08D4: every audit row is copied to the unified log (journal on Linux).
        let mirror = AuditMirror(store: state)
        // W18: the release this manager runs, from where the installer put it.
        let version = ManagerVersion.of(executable: Bundle.main.executablePath ?? CommandLine.arguments[0])
        let connections = c.maximumActiveConnections ?? 32
        let api = ControlAPI(
            operations: operations,
            system: SystemInformation(
                serverBuild: "koala-manager", maximumActiveConnections: connections,
                retention: SystemRetention(
                    auditHours: Int(spool.policy.auditRetention / 3_600),
                    completedLogHours: Int(spool.policy.completedRetention / 3_600)),
                version: version),
            additionalRoutes: routes + [SystemStatusRoute.make(
                version: version, admission: admission, device: UInt64(status.st_dev), mirror: mirror)])
        let socket = c.socket.map { URL(fileURLWithPath: $0) } ?? KoalaPaths.defaultSocket
        let server = LocalAPIServer(
            socketURL: socket, maximumActiveConnections: connections, router: api.router,
            webSockets: RoutingWebSocketAttacher([
                "v1/executions": executions, "v1/file-transfers": transfers.streams,
            ]))
        try server.start()
        log("serving \(socket.path)")

        // Execution results are read from live workers into the ledger.
        Task.detached {
            while true {
                for item in (try? await state.recoveryInventory()) ?? [] where item.vm.observedState == .running {
                    _ = try? await lifecycle.withReadyWorker(vmID: item.vm.id, runID: item.run.id) {
                        _, _, handle in try await ExecutionReconciler(store: state).reconcile(handle)
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        // Logs and audit: producers feed the spool without any API client,
        // the projector turns durable transitions into audit rows, and
        // expired data is pruned.
        let executionLogs = ExecutionLogIngestor(
            store: state, spool: spool, opener: LifecycleExecutionStreamOpener(lifecycle: lifecycle))
        await lifecycle.installOutputDrainer(executionLogs)
        let runtimeRoot = url(c.runtimeRoot)
        let serialLogs = SerialLogIngestor(store: state, spool: spool) { runID in
            (try? RuntimeLayout(root: runtimeRoot, runID: runID))?.serial
        }
        // W10E: a terminated run's console is read to the end, so a run that
        // never reached Running still has its serial log.
        await lifecycle.installRunFinalizer { runID in _ = try? await serialLogs.drain(runID: runID) }
        // C18: directories of runs an earlier manager saw end.
        let finishedRuns = await lifecycle.sweepFinishedRunDirectories { runID in
            (try? await serialLogs.drain(runID: runID)) != nil
        }
        if finishedRuns > 0 { log("removed \(finishedRuns) finished run directories") }
        let projector = AuditProjector(store: state, retention: spool.policy.auditRetention)
        Task.detached { await mirror.run() }
        Task.detached {
            var ticks = 0
            while true {
                _ = await executionLogs.tick()
                _ = try? await serialLogs.tick()
                await spool.flush()
                _ = try? await projector.tick()
                if ticks % 240 == 0 { _ = try? await spool.prune() }
                if ticks % 8 == 0 {
                    await lifecycle.checkLiveness()
                    // A lost helper degrades its run; never a silent fallback.
                    for lost in await lifecycle.checkNetwork() {
                        log("network session lost for run \(lost.runID): Degraded")
                        if let event = try? AuditEventInput(
                            kind: .vmDegraded, vmID: lost.vmID, runID: lost.runID,
                            errorCode: "NETWORK_HELPER_LOST") {
                            _ = try? await spool.audit(event)
                        }
                    }
                }
                ticks += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // Memory pressure and periodic resource inspection.
        #if canImport(Darwin)
        let monitor = DarwinMemoryPressureMonitor { signal in
            Task { await admission.noteMemoryPressure(signal) }
        }
        #else
        // L06B: the Linux sampler reads PSI on every sample (below, every 5 s).
        let monitor: Void = ()
        #endif
        let device = UInt64(status.st_dev)
        Task.detached {
            while true {
                _ = try? await admission.inspectPressure(expectedFilesystemDevice: device)
                try? await Task.sleep(for: .seconds(5))
            }
        }

        // SIGTERM: stop serving and exit; workers keep their VMs and the next
        // manager re-adopts them.
        let terminated = DispatchSemaphore(value: 0)
        let term = installTermination { terminated.signal() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { terminated.wait(); continuation.resume() }
        }
        log("terminating")
        server.stop()
        await spool.flush()
        _ = monitor; _ = term
        exit(0)
    }
}

nonisolated func installTermination(_ handler: @escaping @Sendable () -> Void) -> DispatchSourceSignal {
    installSignalSource(SIGTERM, handler: handler)
}

@main
struct KoalaManagerDaemon {
    static func main() async {
        ignoreSigPipe()  // L01C4: Linux has no SO_NOSIGPIPE
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            if arguments.count == 3, arguments[0] == "worker", arguments[1] == "--run-dir" {
                try await ProductionWorkerProcess.run(
                    runDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL)
                exit(0)
            }
            guard arguments.count == 2, arguments[0] == "--config",
                  let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
                throw DaemonError.usage
            }
            #if os(Linux)
            // L09D: no core of the manager, which resolves secrets; every
            // process it starts inherits RLIMIT_CORE 0 and coredump_filter 0
            // (the worker's memory and the guest's RAM are never in a core).
            try CoreDumps.off(.none)
            // L09F: whether helpers can get their own namespaces and a private /proc here.
            // L10B: through the package's koala-confine, or made here directly.
            switch Namespaces.route {
            case .gateway(let path): log("namespaces: available (helpers start through \(path))")
            case .inProcess: log("namespaces: available")
            case .unavailable(let reason):
                log("namespaces: unavailable (\(reason)); helpers run without a private /proc"
                    + " (the koala package's AppArmor profile allows them)")
            }
            #endif
            try await Manager(configuration: try DaemonConfiguration.load(arguments[1]),
                              configFile: arguments[1], executable: executable).run()
        } catch {
            log("\(error)")
            exit(error is DaemonError ? 2 : 1)
        }
    }
}
