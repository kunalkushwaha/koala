import Darwin
import Foundation
import KoalaCore
import KoalaManager
import KoalaResources
import KoalaWorker

private let observedAt = "2026-10-04T00:00:00.000Z"

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String
}

/// Counts launch attempts; every mutation must fail before reaching it.
private actor CountingRuntime: WorkerRuntimeManaging {
    private(set) var launches = 0
    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        launches += 1
        throw WorkerLaunchFailure.definitelyNotStarted("share fixture never launches")
    }
    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        .confirmedAbsent(evidence: Data("{}".utf8))
    }
    func count() -> Int { launches }
}

private struct UnusedControl: WorkerControlCommunicating {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        throw FixtureFailure(description: "unused")
    }
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        throw FixtureFailure(description: "unused")
    }
}

private struct UnusedJournal: WorkerJournalReading {
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] { [] }
}

private struct HostSample: HostResourceSampling {
    let device: UInt64
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 1 << 34, availableMemoryBytes: 1 << 33,
            memoryPressure: pressure, filesystemCapacityBytes: 1 << 40,
            filesystemAvailableBytes: 1 << 39, filesystemDevice: device)
    }
}

private struct AuthorizationCase: Codable {
    let name: String
    let source: String
    let readOnly: Bool
    let outcome: String
}

private struct BootCase: Codable {
    let name: String
    let outcome: String
    let launches: Int
    let runExists: Bool
}

private struct Report: Codable {
    let schemaVersion: Int
    let stateDatabase: String
    let koalaRoot: String
    let generationOne: [ShareGrantRecord]
    let generationTwo: [ShareGrantRecord]
    let views: [ShareGrantView]
    let authorization: [AuthorizationCase]
    let boots: [BootCase]
}

private func canonical(_ url: URL) throws -> URL {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

private func directory(_ url: URL, mode: mode_t = 0o700) throws -> URL {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    guard chmod(url.path, mode) == 0 else { throw POSIXError(.EPERM) }
    return url
}

private func spec(_ name: String, _ shares: [ShareGrantRequest]) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "name": name,
        "shares": shares.map {
            ["source": $0.source, "destination": $0.destination, "readOnly": $0.readOnly]
        },
    ] as [String: Any], options: [.sortedKeys])
}

private func run(output: URL) async throws -> Report {
    let base = try canonical(output)
    let koala = try directory(base.appendingPathComponent("Koala"))
    let hosts = try directory(base.appendingPathComponent("host"))
    let store = try StateStore(root: koala.appendingPathComponent("state"))
    let koalaRoots = [koala.appendingPathComponent("state"), koala.appendingPathComponent("storage")]

    // Two generations of one VM: read-only source plus writable output, then
    // a replacement spec with a different writable source.
    let source = try directory(hosts.appendingPathComponent("source"), mode: 0o755)
    let output1 = try directory(hosts.appendingPathComponent("output"))
    let output2 = try directory(hosts.appendingPathComponent("output-two"))
    let first = [
        ShareGrantRequest(source: source.path, destination: "/src", readOnly: true),
        ShareGrantRequest(source: output1.path, destination: "/out", readOnly: false),
    ]
    let firstGrants = try ShareGrantAuthorizer.authorize(
        first, koalaRoots: koalaRoots, at: observedAt)
    _ = try await store.createVM(VMCreation(
        id: "share-vm", name: "share-vm", mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: try spec("share-vm", first), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: "create-share-vm", createdAt: observedAt, shareGrants: firstGrants))
    _ = try await store.completeCreation(
        vmID: "share-vm", operationID: "create-share-vm", completedAt: observedAt)
    let second = [
        ShareGrantRequest(source: source.path, destination: "/src", readOnly: true),
        ShareGrantRequest(source: output2.path, destination: "/out", readOnly: false),
    ]
    let secondGrants = try ShareGrantAuthorizer.authorize(
        second, koalaRoots: koalaRoots, at: observedAt)
    _ = try await store.replaceStoppedSpec(SpecAppend(
        vmID: "share-vm", expectedGeneration: 1, normalizedSpec: try spec("share-vm", second),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        createdAt: observedAt, shareGrants: secondGrants))

    // Authorization matrix on the real filesystem.
    let link = hosts.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    let groupWritable = try directory(hosts.appendingPathComponent("group"), mode: 0o775)
    let file = hosts.appendingPathComponent("file")
    _ = FileManager.default.createFile(atPath: file.path, contents: Data())
    let inside = try directory(koala.appendingPathComponent("state/inside"))
    let cases: [(String, String, Bool)] = [
        ("canonical-rw", output2.path, false),
        ("final-symlink", link.path, true),
        ("symlinked-component", link.path + "/.", true),
        ("case-variant", hosts.appendingPathComponent("SOURCE").path, true),
        ("group-writable-rw", groupWritable.path, false),
        ("file", file.path, true),
        ("koala-root", koala.appendingPathComponent("state").path, true),
        ("inside-koala-root", inside.path, true),
        ("contains-koala-root", koala.path, true),
        ("foreign-owner-ro", "/usr/share", true),
        ("foreign-owner-rw", "/usr/share", false),
    ]
    var authorization: [AuthorizationCase] = []
    for (name, path, readOnly) in cases {
        let outcome: String
        do {
            _ = try ShareGrantAuthorizer.authorize(
                [ShareGrantRequest(source: path, destination: "/w", readOnly: readOnly)],
                koalaRoots: koalaRoots, at: observedAt)
            outcome = "authorized"
        } catch let error as ShareGrantError {
            outcome = String(describing: error).components(separatedBy: ":").prefix(2)
                .joined(separator: ":")
        }
        authorization.append(AuthorizationCase(
            name: name, source: path, readOnly: readOnly, outcome: outcome))
    }

    // Boot revalidation through the production lifecycle manager.
    var boots: [BootCase] = []
    let mutations: [(String, () throws -> Void)] = [
        ("broadened", { guard chmod(output2.path, 0o770) == 0 else { throw POSIXError(.EPERM) } }),
        // Restoring the exact authorized identity and mode boots again.
        ("restored", { guard chmod(output2.path, 0o700) == 0 else { throw POSIXError(.EPERM) } }),
        ("replaced", {
            try FileManager.default.moveItem(at: output2, to: hosts.appendingPathComponent("away"))
            _ = try directory(output2)
        }),
        ("symlink", {
            try FileManager.default.removeItem(at: output2)
            try FileManager.default.createSymbolicLink(
                at: output2, withDestinationURL: hosts.appendingPathComponent("away"))
        }),
    ]
    var status = stat()
    guard lstat(koala.path, &status) == 0 else { throw POSIXError(.ENOENT) }
    let device = UInt64(UInt32(bitPattern: status.st_dev))
    for (index, (name, mutate)) in mutations.enumerated() {
        try mutate()
        let runtime = CountingRuntime()
        let manager = LifecycleManager(
            store: store,
            admission: try ResourceAdmissionController(
                store: store, root: koala, sampler: HostSample(device: device),
                budget: ResourceBudget(
                    minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
                    minimumDiskReserveBytes: 0, diskReservePercent: 0,
                    leanOverheadBytes: 1, fullOverheadBytes: 1, jobGrowthBytes: 1,
                    persistentGrowthBytes: 1, maximumConcurrentStarts: 1,
                    maximumConcurrentPreparations: 1, sampleMaximumAgeSeconds: 10,
                    pressureStopConcurrency: 1, pressureStopDeadlineSeconds: 1)),
            runtime: runtime, control: UnusedControl(), journal: UnusedJournal())
        let runID = "run-\(index)-\(name)"
        let outcome: String
        do {
            let vm = try await manager.start(ManagerStartRequest(
                run: RunCreation(
                    id: runID, vmID: "share-vm", operationID: "start-\(runID)",
                    ownerInstanceID: "worker-\(runID)", createdAt: observedAt, leases: [],
                    reservations: [
                        RunReservation(id: "mem-\(runID)", kind: .guestMemory, bytes: 1),
                        RunReservation(id: "ovh-\(runID)", kind: .hostOverhead, bytes: 1),
                        RunReservation(id: "grow-\(runID)", kind: .diskGrowth, bytes: 1),
                    ]),
                expectedFilesystemDevice: device))
            outcome = "launched:\(vm.observedState.rawValue)"
        } catch ManagerError.grantRequired {
            outcome = "GRANT_REQUIRED"
        } catch {
            outcome = "error:\(error)"
        }
        let runExists = (try? await store.run(id: runID)) != nil
        boots.append(BootCase(
            name: name, outcome: outcome, launches: await runtime.count(), runExists: runExists))
    }

    return Report(
        schemaVersion: 1,
        stateDatabase: koala.appendingPathComponent("state/state.sqlite3").path,
        koalaRoot: koala.path,
        generationOne: try await store.shareGrants(vmID: "share-vm", generation: 1),
        generationTwo: try await store.shareGrants(vmID: "share-vm", generation: 2),
        views: try await store.shareGrants(vmID: "share-vm").map(ShareGrantView.init),
        authorization: authorization, boots: boots)
}

@main
private struct KoalaShareGrantFixture {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count == 2 else {
            FileHandle.standardError.write(Data("usage: koala-share-grant-fixture OUTPUT\n".utf8))
            exit(64)
        }
        do {
            let report = try await run(output: URL(fileURLWithPath: arguments[1]))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(report); data.append(0x0a)
            FileHandle.standardOutput.write(data)
        } catch {
            FileHandle.standardError.write(Data("share fixture failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
