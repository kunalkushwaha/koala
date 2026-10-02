import Darwin
import Foundation
import KoalaCore
import KoalaResources

private let fixedTime = "2026-10-03T00:00:00Z"

private struct SuiteReport: Codable {
    let attempted: Int
    let admitted: Int
    let rejected: Int
    let reservations: ResourceReservationSnapshot
    let host: HostResourceSample
    let currentProcess: ProcessResourceMetrics
    let mismatchedProcess: ProcessResourceMetrics
    let resourceReport: ResourceReport
    let cloneLogicalBytes: Int64
    let cloneAllocatedBytes: Int64
    let guestClaimUsedForAdmission: Bool
}

private struct PressureFixtureReport: Codable {
    let phase: String
    let sample: HostResourceSample
    let reservations: ResourceReservationSnapshot
    let pressure: PressureReport?
    let persistentDigest: String
}

private struct ProcessFixtureReport: Codable {
    let identity: ProcessIdentity
    let metrics: ProcessResourceMetrics
}

private actor Counter {
    private(set) var accepted = 0
    private(set) var rejected = 0
    func record(_ success: Bool) {
        if success { accepted += 1 } else { rejected += 1 }
    }
}

private actor UncertainResponder: PressureResponding {
    func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult { .terminationUncertain }
}

@main
enum KoalaResourcesFixture {
    static func main() async throws {
        guard CommandLine.arguments.count >= 2 else { throw FixtureError.usage }
        switch CommandLine.arguments[1] {
        case "sample":
            guard CommandLine.arguments.count == 3 else { throw FixtureError.usage }
            try write(try DarwinResourceSampler().sample(
                root: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)))
        case "suite":
            guard CommandLine.arguments.count == 3 else { throw FixtureError.usage }
            try await suite(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        case "pressure-setup":
            guard CommandLine.arguments.count == 4 else { throw FixtureError.usage }
            try await pressureSetup(
                state: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
                volume: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true))
        case "pressure-check":
            guard CommandLine.arguments.count == 4 else { throw FixtureError.usage }
            try await pressureCheck(
                state: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
                volume: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true))
        case "process":
            guard CommandLine.arguments.count == 3,
                  let pid = Int32(CommandLine.arguments[2]) else { throw FixtureError.usage }
            let sampler = DarwinResourceSampler()
            let identity = try sampler.processIdentity(pid: pid)
            try write(ProcessFixtureReport(
                identity: identity,
                metrics: sampler.processMetrics(identity: identity, source: "external-process")))
        default:
            throw FixtureError.usage
        }
    }

    private static func suite(_ evidence: URL) async throws {
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let state = evidence.appendingPathComponent("state", isDirectory: true)
        let files = evidence.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let store = try StateStore(root: state, managerID: "c08-suite")
        for index in 0..<32 {
            let id = String(format: "%02d", index)
            try await makeVM(store, id: id, mode: .job)
        }
        let capacity = AdmissionCapacity(
            physicalMemoryBytes: 1000, memoryReserveBytes: 200,
            filesystemCapacityBytes: 1000, filesystemAvailableBytes: 1000,
            diskReserveBytes: 200)
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<32 {
                group.addTask {
                    let id = String(format: "%02d", index)
                    do {
                        _ = try await store.beginAdmittedRun(run(id), capacity: capacity)
                        await counter.record(true)
                    } catch {
                        await counter.record(false)
                    }
                }
            }
        }
        let reservations = try await store.resourceReservations()

        let sampler = DarwinResourceSampler()
        let host = try sampler.sample(root: evidence)
        let identity = try sampler.processIdentity(pid: getpid())
        let current = sampler.processMetrics(identity: identity, source: "fixture")
        let mismatch = sampler.processMetrics(identity: ProcessIdentity(
            pid: identity.pid, startSeconds: identity.startSeconds + 1,
            startMicroseconds: identity.startMicroseconds), source: "reused-pid")

        let template = files.appendingPathComponent("blank.ext4")
        let descriptor = open(template.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0, ftruncate(descriptor, 64 * 1024 * 1024) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            throw FixtureError.system("sparse template")
        }
        close(descriptor)
        var logical: Int64 = 0
        var allocated: Int64 = 0
        var fileMetrics: [FileResourceMetrics] = []
        for index in 0..<8 {
            let clone = files.appendingPathComponent("clone-\(index).ext4")
            guard clonefile(template.path, clone.path, 0) == 0 else {
                throw FixtureError.system("clonefile: \(errno)")
            }
            let metric = try sampler.fileMetrics(at: clone, beneath: evidence)
            logical += metric.logicalBytes.value ?? 0
            allocated += metric.allocatedBytes.value ?? 0
            fileMetrics.append(metric)
        }
        let report = try ResourceReporter.report(
            sample: host, budget: .production, reservations: reservations,
            configuredGuestMemoryBytes: reservations.guestMemoryBytes,
            guestReportedMemoryBytes: 1, worker: current, files: fileMetrics)
        try write(SuiteReport(
            attempted: 32, admitted: await counter.accepted,
            rejected: await counter.rejected, reservations: reservations,
            host: host, currentProcess: current, mismatchedProcess: mismatch,
            resourceReport: report, cloneLogicalBytes: logical,
            cloneAllocatedBytes: allocated, guestClaimUsedForAdmission: false))
    }

    private static func pressureSetup(state: URL, volume: URL) async throws {
        let sentinel = volume.appendingPathComponent("persistent.data")
        try Data("persistent-c08\n".utf8).write(to: sentinel, options: .atomic)
        let sampler = DarwinResourceSampler()
        let sample = try sampler.sample(root: volume)
        let store = try StateStore(root: state, managerID: "c08-pressure-setup")
        try await makeVM(store, id: "persistent", mode: .service)
        let budget = pressureBudget()
        let controller = try ResourceAdmissionController(
            store: store, root: volume, sampler: sampler,
            responder: UncertainResponder(), budget: budget)
        _ = try await controller.admitRun(
            run("persistent", mode: .service, guest: 1024 * 1024,
                overhead: 1024 * 1024, growth: 16 * 1024 * 1024),
            expectedFilesystemDevice: sample.filesystemDevice)
        try write(PressureFixtureReport(
            phase: "setup", sample: sample,
            reservations: try await store.resourceReservations(), pressure: nil,
            persistentDigest: try sha256(sentinel)))
    }

    private static func pressureCheck(state: URL, volume: URL) async throws {
        let sentinel = volume.appendingPathComponent("persistent.data")
        let sampler = DarwinResourceSampler()
        let sample = try sampler.sample(root: volume)
        let store = try StateStore(root: state, managerID: "c08-pressure-check")
        let controller = try ResourceAdmissionController(
            store: store, root: volume, sampler: sampler,
            responder: UncertainResponder(), budget: pressureBudget())
        let pressure = try await controller.inspectPressure(
            expectedFilesystemDevice: sample.filesystemDevice, actualENOSPC: true)
        try write(PressureFixtureReport(
            phase: "critical", sample: sample,
            reservations: try await store.resourceReservations(), pressure: pressure,
            persistentDigest: try sha256(sentinel)))
    }

    private static func pressureBudget() -> ResourceBudget {
        ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 1,
            minimumDiskReserveBytes: 0, diskReservePercent: 10,
            leanOverheadBytes: 1024 * 1024, fullOverheadBytes: 1024 * 1024,
            jobGrowthBytes: 16 * 1024 * 1024,
            persistentGrowthBytes: 16 * 1024 * 1024,
            maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
            sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 1,
            pressureStopDeadlineSeconds: 1)
    }

    private static func makeVM(
        _ store: StateStore, id: String, mode: VMMode
    ) async throws {
        _ = try await store.createVM(VMCreation(
            id: id, name: id, mode: mode,
            cleanupPolicy: mode == .job ? .remove : .retain,
            normalizedSpec: Data("{\"id\":\"\(id)\"}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-\(id)", createdAt: fixedTime))
        try await store.markVMStopped(id)
    }

    private static func run(
        _ id: String, mode: VMMode = .job, guest: Int64 = 200,
        overhead: Int64 = 100, growth: Int64 = 100
    ) -> RunCreation {
        RunCreation(
            id: "run-\(id)", vmID: id, operationID: "start-\(id)",
            ownerInstanceID: "fixture", createdAt: fixedTime, leases: [],
            reservations: [
                RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: guest),
                RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: overhead),
                RunReservation(id: "growth-\(id)", kind: .diskGrowth, bytes: growth),
            ])
    }

    private static func sha256(_ url: URL) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", url.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let digest = String(decoding: data, as: UTF8.self).split(separator: " ").first else {
            throw FixtureError.system("shasum")
        }
        return String(digest)
    }

    private static func write<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        FileHandle.standardOutput.write(try encoder.encode(value))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

private enum FixtureError: Error {
    case usage
    case system(String)
}
