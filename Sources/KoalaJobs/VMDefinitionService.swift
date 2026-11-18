import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore
import KoalaNetwork
import KoalaRuntime

// W07B1: the public VM definition API — create, list, inspect, stopped-only
// spec replacement and removal of environment and service VMs. Creation
// reuses the job path's artifact, share and storage steps.

public struct VMSummaryView: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mode: String
    public let observedState: String
    public let specGeneration: Int64
    public let currentRunId: String?
    public let activeOperationId: String?
}

public struct VMListView: Codable, Equatable, Sendable {
    public let items: [VMSummaryView]
    public let nextCursor: String?
}

/// `VMResponse` (public-api.schema.json): the spec is the normalized object.
public struct VMDetailView: Sendable {
    public let id: String
    public let name: String
    public let mode: String
    public let observedState: String
    public let specGeneration: Int64
    public let currentRunId: String?
    public let cleanupPolicy: String
    public let spec: Data
    public let etag: String
    /// S01B2B: whether the live run has a network session in this manager,
    /// and its bound listeners (`run_networks.published_json`) when it does.
    public var attached = false
    public var publishedJSON = "[]"
    /// W09B2: the live run's primary execution (service and job modes), so a
    /// client can read its logs or attach to it.
    public var primaryExecutionId: String?
    /// W10B: for a Failed VM, its newest failed operation and why.
    public var lastFailure: OperationFailureSnapshot?

    /// S01A2: the host-service aliases the guest will see, derived from the
    /// spec alone; a policy the compiler refuses is reported instead.
    func network(_ specObject: [String: Any]) -> [String: Any] {
        // #485 N4: a stored spec today's parser refuses (a public-suffix grant
        // in a spec made before W19B F1, say) reports that refusal, not an
        // empty network.
        let validated: ValidatedVMSpec
        do {
            validated = try ConfigurationParser.validateVMSpec(spec)
        } catch let error as ConfigurationError {
            return ["aliases": [], "policyError": ["pointer": error.pointer, "reason": error.message]]
        } catch {
            return ["aliases": []]
        }
        let network = validated.spec.network
        do {
            let compiled = try NetworkPolicyCompiler.compile(network, routes: NetworkRouteSnapshot(
                routeRevision: 1, prohibitedPrefixes: [], protectedPrefixes: [], hostPrefixes: []))
            var view: [String: Any] = ["aliases": compiled.aliasViews.map {
                ["name": $0.name, "guestAddress": $0.guestAddress, "finalAddress": $0.finalAddress,
                 "grants": $0.grants] as [String: Any]
            }]
            // B01A2: broker grants, only when the spec has them.
            if !compiled.brokers.isEmpty {
                view["brokers"] = compiled.brokers.map {
                    ["name": $0.dnsName, "grant": $0.name, "guestAddress": $0.guestAddress, "port": 80,
                     "policy": $0.policy, "limits": $0.limits] as [String: Any]
                }
            }
            return view
        } catch let error as NetworkPolicyError {
            return ["aliases": [], "policyError": ["pointer": error.pointer, "reason": error.reason]]
        } catch {
            return ["aliases": []]
        }
    }

    public func json() throws -> Data {
        guard let specObject = try JSONSerialization.jsonObject(with: spec) as? [String: Any] else {
            throw StateStoreError.invalidInput("stored spec")
        }
        var object: [String: Any] = [
            "id": id, "name": name, "mode": mode, "observedState": observedState,
            "specGeneration": specGeneration, "cleanupPolicy": cleanupPolicy, "spec": specObject,
        ]
        object["currentRunId"] = currentRunId ?? NSNull()
        object["primaryExecutionId"] = primaryExecutionId ?? NSNull()
        if let lastFailure {
            var failure: [String: Any] = ["code": lastFailure.code, "operationId": lastFailure.operationID]
            if let reason = lastFailure.reason { failure["reason"] = reason }
            if let at = lastFailure.completedAt { failure["at"] = at }
            object["lastFailure"] = failure
        }
        var network = network(specObject)
        network["attached"] = attached
        network["published"] = attached
            ? (try? JSONSerialization.jsonObject(with: Data(publishedJSON.utf8))) as? [Any] ?? []
            : []
        object["network"] = network
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

public enum VMDefinitionError: Error, Equatable, Sendable {
    /// A spec replacement may not change these; runtime changes use
    /// `POST /v1/vms/{id}/runtime-updates`.
    case immutableField(String)
    case preconditionFailed
    /// Another live VM has this name.
    case nameInUse
}

public actor VMDefinitionService {
    public static let createScope = "POST /v1/vms"
    public static let maximumPageSize = 200

    private let state: StateStore
    private let operations: OperationService
    private let components: LocalProductionJobComponents
    private let cleanup: JobCleanupCoordinator
    private let cursors: CursorCodec
    private let removalPoll: Duration
    /// Optional operator diagnostics for failed background work.
    private let diagnostics: (@Sendable (String) -> Void)?
    /// S01B2B: whether a run has a live network session (the manager's
    /// session table); absent when no helper is configured.
    private let networkPresence: (@Sendable (String) async -> Bool)?
    /// W17A: host measurements of live runs; nil gives reservations only.
    private let usage: (any VMUsageSampling)?

    /// `components` must use resolvers configured for environment and service
    /// modes; `cleanup` must be running (it performs removals).
    public init(
        state: StateStore, operations: OperationService,
        components: LocalProductionJobComponents, cleanup: JobCleanupCoordinator,
        cursors: CursorCodec = CursorCodec(), removalPoll: Duration = .milliseconds(200),
        diagnostics: (@Sendable (String) -> Void)? = nil,
        networkPresence: (@Sendable (String) async -> Bool)? = nil,
        usage: (any VMUsageSampling)? = nil
    ) {
        self.state = state; self.operations = operations; self.components = components
        self.cleanup = cleanup; self.cursors = cursors; self.removalPoll = removalPoll
        self.diagnostics = diagnostics
        self.networkPresence = networkPresence
        self.usage = usage
    }

    // MARK: Create

    public func create(_ request: APIRequest) async throws -> OperationReceipt {
        let validated = try ConfigurationParser.validateVMSpec(request.body)
        guard validated.spec.mode != .job else {
            throw ConfigurationError(
                code: "INVALID_SPEC", pointer: "/mode",
                message: "Jobs are submitted with POST /v1/jobs.")
        }
        // C37 (#413): the requested name is kept on the operation, so a
        // create that fails can be found by it.
        let receipt = try await operations.accept(
            kind: "vm.create", scope: Self.createScope, request: request,
            resourceID: UUID().uuidString.lowercased(), resultFields: ["name": validated.spec.name])
        if receipt.replayed { return receipt }
        // Active names are unique (vm_active_name): refuse at once, after the
        // replay check so a keyed retry of a finished create still replays.
        if try await state.vms().contains(where: {
            $0.name == validated.spec.name && $0.observedState != .deleted
        }) {
            try? await operations.complete(
                id: receipt.operationId, state: .failed, checkpoint: "vm-create-refused",
                errorCode: "CONFLICT")
            throw VMDefinitionError.nameInUse
        }
        if let vmID = receipt.resourceId {
            let canonical = String(decoding: validated.canonicalData, as: UTF8.self)
            let operationID = receipt.operationId
            let name = validated.spec.name
            Task { await self.runCreate(operationID: operationID, vmID: vmID, name: name, spec: canonical) }
        }
        return receipt
    }

    func runCreate(operationID: String, vmID: String, name: String? = nil, spec: String) async {
        func id() -> String { UUID().uuidString.lowercased() }
        let now = Self.timestamp(Date())
        let identity = JobIdentity(
            operationID: operationID, vmID: vmID, runID: id(), createOperationID: id(),
            startOperationID: id(), executionID: id(), executionOperationID: id(),
            writableDiskID: id())
        let intent = JobIntentSnapshot(
            identity: identity, canonicalSpecJSON: spec, requestDigest: "", state: "running",
            checkpoint: "accepted", retryAfter: nil, lastError: nil, attemptCount: 0,
            cancelRequested: false, createdAt: now, updatedAt: now)
        do {
            // Preparation reservations require their operation to be running.
            try await state.advanceOperation(
                id: operationID, state: .running, checkpoint: "vm-creating")
            let artifacts = try await components.resolveArtifacts(intent)
            try await components.admitPreparation(intent, artifacts: artifacts)
            let vm = try await components.ensureVM(intent, artifacts: artifacts)
            _ = try await components.ensureStorage(intent, artifacts: artifacts, vm: vm)
            // W08D2: the audit row for vm.created carries the stored spec's
            // grants. The VM exists by now: a digest that can't be computed
            // is left out, never a failed create.
            var created: [String: Any] = ["vmId": vmID]
            if let name { created["name"] = name }
            if let stored = try? await state.currentSpec(vmID: vmID) {
                created["authorityDigest"] = try? SpecAuthority.digest(canonicalSpec: Data(stored.normalizedJSON.utf8))
            }
            try await operations.complete(
                id: operationID, state: .succeeded, checkpoint: "vm-created",
                resultJSON: try Self.result(created))
        } catch {
            diagnostics?("vm.create \(operationID) failed: \(error)")
            await failCreate(operationID: operationID, vmID: vmID, name: name,
                             createOperationID: identity.createOperationID,
                             code: Self.code(error), reason: Self.reason(error))
        }
    }

    private func failCreate(operationID: String, vmID: String, name: String? = nil,
                            createOperationID: String?, code: String, reason: String? = nil) async {
        let now = Self.timestamp(Date())
        _ = try? await state.releaseOperationReservations(operationID: operationID, releasedAt: now)
        if let createOperationID, let vm = try? await state.vm(id: vmID), vm.observedState == .creating {
            _ = try? await state.failCreation(
                vmID: vmID, operationID: createOperationID, errorCode: code, completedAt: now)
        }
        // C32: the reason, when there is one a person can act on, is the
        // result's `reason`, which `--wait` prints after the code. C37: the
        // result always names the VM (its ID for the audit event, its name for
        // a later lookup by name), with or without a reason.
        var result: [String: Any] = ["vmId": vmID]
        // Recovery doesn't know the name; the accepted result has it.
        var known = name
        if known == nil { known = Self.acceptedName(try? await operations.operation(id: operationID)) }
        if let known { result["name"] = known }
        if let reason { result["reason"] = reason }
        try? await operations.complete(
            id: operationID, state: .failed, checkpoint: "vm-create-failed",
            resultJSON: try? Self.result(result), errorCode: code)
    }

    /// Startup: creation interrupted by a manager stop fails explicitly (its
    /// VM, if recorded, becomes `Failed` and can be removed); removal
    /// interrupted by a stop resumes waiting for the cleanup coordinator.
    public func recover() async throws {
        let now = Self.timestamp(Date())
        for operation in try await state.nonterminalOperations(kinds: ["vm.create"]) {
            _ = try? await state.releaseOperationReservations(
                operationID: operation.id, releasedAt: now)
            try? await operations.complete(
                id: operation.id, state: .failed, checkpoint: "vm-create-failed",
                errorCode: "VM_CREATE_INTERRUPTED")
        }
        // The inner create of an interrupted environment/service VM; jobs are
        // resumed by their own coordinator.
        for operation in try await state.nonterminalOperations(kinds: ["create"]) {
            guard let vmID = operation.vmID, let vm = try? await state.vm(id: vmID),
                  vm.mode != .job, vm.observedState == .creating else { continue }
            _ = try? await state.failCreation(
                vmID: vmID, operationID: operation.id, errorCode: "VM_CREATE_INTERRUPTED",
                completedAt: now)
        }
        for operation in try await state.nonterminalOperations(kinds: ["vm.remove"]) {
            guard let vmID = operation.vmID else { continue }
            await cleanup.notifyCleanup(vmID: vmID)
            Task { await self.awaitRemoval(operationID: operation.id, vmID: vmID) }
        }
    }

    // MARK: List and inspect

    public func list(limit: Int?, cursor: String?) async throws -> VMListView {
        let size = min(max(limit ?? 50, 1), Self.maximumPageSize)
        var vms = try await state.vms().filter { $0.observedState != .deleted }
        if let cursor {
            let page = try cursors.decode(cursor)
            guard let index = vms.firstIndex(where: { $0.id == page.lastID }) else {
                throw StateStoreError.invalidInput("cursor")
            }
            vms = Array(vms[(index + 1)...])
        }
        let live = Dictionary(
            try await state.recoveryInventory().map { ($0.vm.id, $0) }, uniquingKeysWith: { a, _ in a })
        let page = Array(vms.prefix(size))
        let items = page.map { vm in
            VMSummaryView(
                id: vm.id, name: vm.name, mode: vm.mode.rawValue,
                observedState: vm.observedState.rawValue,
                specGeneration: vm.currentSpecGeneration,
                currentRunId: live[vm.id]?.run.id,
                activeOperationId: live[vm.id]?.activeOperation?.id)
        }
        let next = vms.count > size && !page.isEmpty
            ? try cursors.encode(PageCursor(lastID: page.last!.id, limit: size)) : nil
        return VMListView(items: items, nextCursor: next)
    }

    public func inspect(id: String) async throws -> VMDetailView {
        let vm = try await state.vm(id: id)
        guard vm.observedState != .deleted else { throw StateStoreError.notFound("vm \(id)") }
        let spec = try await state.currentSpec(vmID: id)
        let run = try await state.recoveryItem(vmID: id)?.run.id
        var detail = VMDetailView(
            id: vm.id, name: vm.name, mode: vm.mode.rawValue,
            observedState: vm.observedState.rawValue, specGeneration: spec.generation,
            currentRunId: run, cleanupPolicy: vm.cleanupPolicy.rawValue,
            spec: Data(spec.normalizedJSON.utf8),
            etag: VMGenerationETag.value(vmID: vm.id, generation: spec.generation))
        if let run { detail.primaryExecutionId = try? await state.primaryExecution(runID: run)?.id }
        if vm.observedState == .failed { detail.lastFailure = try? await state.latestFailure(vmID: vm.id) }
        // Presence is the manager's live session, never inferred from state.
        if let run, let networkPresence, await networkPresence(run),
           let record = try await state.runNetwork(runID: run) {
            detail.attached = true
            detail.publishedJSON = record.publishedJSON
        }
        return detail
    }

    // MARK: Stats (W09A2A)

    /// `GET /v1/vms/{id}/stats`: the manager's admitted reservations for the
    /// live run, with provenance and a timestamp (`host`), and since W17A
    /// what the run uses as the host observes it (`usage`). Guest figures are
    /// reported as unavailable rather than invented.
    public func stats(id: String) async throws -> Data {
        let vm = try await state.vm(id: id)
        guard vm.observedState != .deleted else { throw StateStoreError.notFound("vm \(id)") }
        let live = try await state.recoveryItem(vmID: id)
        let reservations = live == nil ? [] : try await state.resourceReservations().runs
        var sample: VMUsageSample?
        if let live { sample = await self.sample(vm: vm, run: live.run) }
        let view = statsView(vm: vm, run: live?.run, reservations: reservations, sample: sample)
        return try JSONSerialization.data(withJSONObject: view, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// W17A: `GET /v1/stats`: one view per VM with a live run, by name.
    public func allStats() async throws -> Data {
        let live = try await state.recoveryInventory()
            .filter { $0.vm.observedState != .deleted }
            .sorted { ($0.vm.name, $0.vm.id) < ($1.vm.name, $1.vm.id) }
        let reservations = live.isEmpty ? [] : try await state.resourceReservations().runs
        // Every VM is sampled at once: a silent guest costs its 2 s deadline
        // once, not once per VM.
        let samples = await withTaskGroup(of: (Int, VMUsageSample?).self) { group in
            for (index, entry) in live.enumerated() {
                group.addTask { (index, await self.sample(vm: entry.vm, run: entry.run)) }
            }
            var result = [VMUsageSample?](repeating: nil, count: live.count)
            for await (index, sample) in group { result[index] = sample }
            return result
        }
        let views = live.enumerated().map { index, entry in
            statsView(vm: entry.vm, run: entry.run, reservations: reservations, sample: samples[index])
        }
        let object: [String: Any] = ["sampledAt": Self.timestamp(Date()), "vms": views]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// What the host and the guest say about one live run, sampled together.
    private func sample(vm: VMSnapshot, run: RunSnapshot) async -> VMUsageSample? {
        guard let usage else { return nil }
        async let host = usage.host(vm: vm, run: run)
        async let guest = usage.guest(run: run)
        return VMUsageSample(host: await host, guest: await guest)
    }

    private func statsView(
        vm: VMSnapshot, run: RunSnapshot?, reservations: [LiveRunReservation], sample: VMUsageSample?
    ) -> [String: Any] {
        var object: [String: Any] = [
            "vmId": vm.id, "name": vm.name, "observedState": vm.observedState.rawValue,
            "sampledAt": Self.timestamp(Date()), "provenance": "manager-reservations",
            "guest": ["available": false,
                      "reason": run == nil ? "the VM is not running" : "this manager collects no guest figures"],
        ]
        object["currentRunId"] = run?.id ?? NSNull()
        if let run, let reservation = reservations.first(where: { $0.runID == run.id }) {
            object["host"] = [
                "mode": reservation.mode.rawValue, "startedAt": reservation.startedAt,
                "guestMemoryBytes": reservation.guestMemoryBytes,
                "hostOverheadBytes": reservation.hostOverheadBytes,
                "diskGrowthBytes": reservation.diskGrowthBytes,
            ] as [String: Any]
        } else {
            object["host"] = NSNull()
        }
        if run != nil, let sample {
            object["usage"] = sample.host.json
            var guestObject = sample.guest.json
            guestObject["sampledAt"] = Self.timestamp(sample.guest.sampledAt)
            object["guest"] = guestObject
        } else {
            object["usage"] = NSNull()
        }
        return object
    }

    // MARK: Spec replacement

    /// Replaces a stopped VM's spec. The If-Match tag must name the current
    /// generation; image, runtime, profile and mode are immutable here.
    public func replaceSpec(id: String, request: APIRequest) async throws
        -> (OperationReceipt, String?) {
        let validated = try ConfigurationParser.validateVMSpec(request.body)
        let receipt = try await operations.accept(
            kind: "vm.spec", scope: "PUT /v1/vms/\(id)/spec", request: request,
            resourceID: id, vmID: id)
        if receipt.replayed { return (receipt, nil) }
        do {
            let vm = try await state.vm(id: id)
            guard vm.observedState != .deleted else { throw StateStoreError.notFound("vm \(id)") }
            let current = try await state.currentSpec(vmID: id)
            guard request.headers["if-match"]
                == VMGenerationETag.value(vmID: id, generation: current.generation) else {
                throw VMDefinitionError.preconditionFailed
            }
            guard vm.observedState == .stopped else {
                throw StateStoreError.invalidState("vm \(id) is not stopped")
            }
            let existing = try ConfigurationParser.validateVMSpec(
                Data(current.normalizedJSON.utf8)).spec
            let next = validated.spec
            guard next.mode == existing.mode else { throw VMDefinitionError.immutableField("/mode") }
            guard next.image.kind == existing.image.kind,
                  next.image.reference == existing.image.reference,
                  next.image.digest == nil || next.image.digest == current.imageDigest else {
                throw VMDefinitionError.immutableField("/image")
            }
            guard next.runtime == nil || next.runtime?.bundleDigest == current.runtimeDigest else {
                throw VMDefinitionError.immutableField("/runtime")
            }
            guard next.profile == nil || next.profile == existing.profile else {
                throw VMDefinitionError.immutableField("/profile")
            }
            let canonical = try OCIProductionJobArtifactResolver.resolvedSpec(
                validated.canonicalData, imageDigest: current.imageDigest,
                runtimeDigest: current.runtimeDigest, profile: existing.profile,
                resources: next.resources ?? existing.resources)
            let parsed = try ConfigurationParser.validateVMSpec(canonical).spec
            let grants = try await components.authorizeShares(parsed.shares)
            let generation = try await state.replaceStoppedSpec(SpecAppend(
                vmID: id, expectedGeneration: current.generation, normalizedSpec: canonical,
                imageDigest: current.imageDigest, runtimeDigest: current.runtimeDigest,
                profileID: current.profileID, createdAt: Self.timestamp(Date()),
                shareGrants: grants))
            // W08D2: the audit row for spec.updated compares the grants. The
            // spec is replaced by now: a digest that can't be computed is left
            // out, never a failed replacement.
            var replaced: [String: Any] = ["vmId": id, "specGeneration": generation]
            replaced["authorityDigest"] = try? SpecAuthority.digest(canonicalSpec: canonical)
            replaced["previousAuthorityDigest"] = try? SpecAuthority.digest(
                canonicalSpec: Data(current.normalizedJSON.utf8))
            try await operations.complete(
                id: receipt.operationId, state: .succeeded, checkpoint: "spec-replaced",
                resultJSON: try Self.result(replaced))
            let done = OperationReceipt(
                operationId: receipt.operationId, state: OperationState.succeeded.rawValue,
                kind: receipt.kind, resourceId: id, replayed: false)
            return (done, VMGenerationETag.value(vmID: id, generation: generation))
        } catch {
            try? await operations.complete(
                id: receipt.operationId, state: .failed, checkpoint: "spec-replace-failed",
                errorCode: Self.code(error))
            throw error
        }
    }

    // MARK: Removal

    /// Removes a stopped or failed VM: its private disk is deleted and named
    /// volumes are detached, never deleted. The cleanup coordinator performs
    /// the removal under this request's remove operation.
    public func remove(id: String, request: APIRequest) async throws -> OperationReceipt {
        let vm = try await state.vm(id: id)
        guard vm.observedState != .deleted else { throw StateStoreError.notFound("vm \(id)") }
        if let tag = request.headers["if-match"] {
            let current = try await state.currentSpec(vmID: id)
            guard tag == VMGenerationETag.value(vmID: id, generation: current.generation) else {
                throw VMDefinitionError.preconditionFailed
            }
        }
        guard [.stopped, .failed].contains(vm.observedState) else {
            throw StateStoreError.invalidState("vm \(id) cannot be removed while \(vm.observedState.rawValue)")
        }
        let receipt = try await operations.accept(
            kind: "vm.remove", scope: "DELETE /v1/vms/\(id)", request: request,
            resourceID: id, vmID: id)
        if receipt.replayed { return receipt }
        do {
            _ = try await state.beginVMDeletion(LifecycleOperationRequest(
                id: UUID().uuidString.lowercased(), vmID: id, kind: "remove",
                createdAt: Self.timestamp(Date())))
        } catch {
            try? await operations.complete(
                id: receipt.operationId, state: .failed, checkpoint: "vm-remove-failed",
                errorCode: Self.code(error))
            throw error
        }
        await cleanup.notifyCleanup(vmID: id)
        let operationID = receipt.operationId
        Task { await self.awaitRemoval(operationID: operationID, vmID: id) }
        return receipt
    }

    func awaitRemoval(operationID: String, vmID: String) async {
        while true {
            if let vm = try? await state.vm(id: vmID), vm.observedState == .deleted {
                try? await operations.complete(
                    id: operationID, state: .succeeded, checkpoint: "vm-removed",
                    resultJSON: try? Self.result(["vmId": vmID]))
                return
            }
            try? await Task.sleep(for: removalPoll)
        }
    }

    // MARK: Helpers

    static func code(_ error: Error) -> String {
        switch error {
        case ProductionJobComponentError.definite(let code): return code
        case ProductionJobComponentError.refused(let code, _): return code
        case ProductionJobComponentError.identityConflict: return "CONFLICT"
        case VMDefinitionError.immutableField: return "INVALID_SPEC"
        case VMDefinitionError.preconditionFailed, StateStoreError.generationConflict:
            return "STALE_GENERATION"
        case StateStoreError.invalidState: return "INVALID_STATE"
        case VMDefinitionError.nameInUse, StateStoreError.constraint: return "CONFLICT"
        case StateStoreError.notFound: return "NOT_FOUND"
        case is ConfigurationError: return "INVALID_SPEC"
        default: return "VM_OPERATION_FAILED"
        }
    }

    /// C32: the reason a person reads, for the failures that have one.
    static func reason(_ error: Error) -> String? {
        if case ProductionJobComponentError.refused(_, let reason) = error { return reason }
        return nil
    }

    /// C37: the requested name kept in a create operation's result.
    static func acceptedName(_ view: OperationView?) -> String? {
        guard case .object(let object)? = view?.result, case .string(let name)? = object["name"] else { return nil }
        return name
    }

    static func result(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
