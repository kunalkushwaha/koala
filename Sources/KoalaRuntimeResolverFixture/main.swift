import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
@_spi(Testing) import KoalaCore
import KoalaManager
import KoalaRuntime
import KoalaRuntimeBundle
import KoalaRuntimeUpdate
import KoalaStorage
import KoalaWorker
import SystemPackage

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct BootEvidence: Codable {
    let generation: Int64
    let runtimeDigest: String
    let ready: Bool
    let persistenceProbe: Bool
    let terminationConfirmed: Bool
    let planRuntimeDigest: String
    let planProfile: String
    let writableDevice: UInt64
    let writableInode: UInt64
    let writableSize: Int64
}

private struct ProfileEvidence: Codable {
    let profile: String
    let vmID: String
    let imageDigest: String
    let initialRuntimeDigest: String
    let updateRuntimeDigest: String
    let failedRuntimeDigest: String
    let initialPruneBlocked: Bool
    let successfulBoots: [BootEvidence]
    let failedGeneration: Int64
    let failedState: String
    let failedDiagnosticsRetained: Bool
    let finalGeneration: Int64
    let finalRuntimeDigest: String
    let diskIdentityStable: Bool
    let diskCapacityStable: Bool
    let sentinel: String
    let protectedBundles: Bool
    let unusedBundlePruned: Bool
}

private struct FixtureReport: Codable {
    let schemaVersion: Int
    let publicKeyBase64: String
    let profiles: [ProfileEvidence]
}

private struct BundleSet {
    let initial: String
    let update: String
    let failed: String
    let unused: String
}

private final class BundleWriter {
    let root: URL
    let f02: URL
    let f08: URL
    let keyID = "c10c-evidence-key"
    let key = Curve25519.Signing.PrivateKey()

    init(root: URL, f02: URL, f08: URL) throws {
        self.root = root; self.f02 = f02; self.f08 = f08
        try directory(root)
        try directory(root.appendingPathComponent("bundles"))
        try directory(root.appendingPathComponent("bundles/sha256"))
    }

    var trust: RuntimeTrustStore {
        get throws { try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]) }
    }

    func makeSets() throws -> [WorkerProfile: BundleSet] {
        let lean = BundleSet(
            initial: try make(profile: .lean, character: "a", kernel: f02
                .appendingPathComponent("vmlinux.container")),
            update: try make(profile: .lean, character: "b", kernel: f08
                .appendingPathComponent("vmlinux.container")),
            failed: try make(profile: .lean, character: "c", kernel: nil),
            unused: try make(profile: .lean, character: "d", kernel: f02
                .appendingPathComponent("vmlinux.container")))
        let full = BundleSet(
            initial: try make(profile: .full, character: "e", kernel: f08
                .appendingPathComponent("vmlinux.container")),
            update: try make(profile: .full, character: "f", kernel: f08
                .appendingPathComponent("vmlinux.container")),
            failed: try make(profile: .full, character: "0", kernel: nil),
            unused: try make(profile: .full, character: "1", kernel: f08
                .appendingPathComponent("vmlinux.container")))
        return [.lean: lean, .full: full]
    }

    private func make(
        profile: WorkerProfile, character: Character, kernel: URL?
    ) throws -> String {
        let digest = "sha256:" + String(repeating: character, count: 64)
        let bundle = root.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))")
        try directory(bundle); try directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try directory(blobs)
        var sources: [(String, URL?)]
        if profile == .lean {
            sources = [
                ("kernel", kernel),
                ("init-filesystem", f02.appendingPathComponent("init.ext4")),
                ("base-filesystem", f02.appendingPathComponent("base.ext4")),
            ]
        } else {
            sources = [
                ("kernel", kernel),
                ("root-filesystem", f08.appendingPathComponent("root-8192.ext4")),
                ("package-lock", f08.appendingPathComponent("package-lock.txt")),
                ("control-base-filesystem", f02.appendingPathComponent("base.ext4")),
                ("control-writable-template", f02.appendingPathComponent("writable.ext4")),
            ]
        }
        var artifacts: [RuntimeArtifactDescriptor] = []
        for (role, source) in sources {
            let data: Data?
            let hash: String
            let size: Int64
            if let source {
                hash = try sha256(source)
                size = try fileSize(source)
                data = nil
            } else {
                let invalid = Data("signed-nonbootable-kernel".utf8)
                hash = Self.sha256(invalid); size = Int64(invalid.count); data = invalid
            }
            let destination = blobs.appendingPathComponent(hash)
            if !FileManager.default.fileExists(atPath: destination.path) {
                if let data { try file(destination, data) }
                else {
                    guard clonefile(source!.path, destination.path, 0) == 0 else {
                        throw WorkerError.backend("bundle clone errno \(errno)")
                    }
                    guard chmod(destination.path, 0o600) == 0 else {
                        throw WorkerError.backend("bundle mode errno \(errno)")
                    }
                }
            }
            artifacts.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: size))
        }
        let family: RuntimeProfileFamily = profile == .lean ? .lean : .full
        let manifest = RuntimeManifest(
            runtimeDigest: digest, profileFamily: family,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0),
                maximum: .init(major: 1, minor: 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: "bc994b88df46207fad7775b0eabc51947e315881",
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: artifacts,
            operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: profile == .lean ? "f02-lean-v1" : "f08-full-v1")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try file(bundle.appendingPathComponent("manifest.json"), manifestData)
        try file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.sha256(manifestData),
                signatureBase64: try key.signature(for: manifestData)
                    .base64EncodedString())))
        return digest
    }

    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeBundleError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        guard let value = try FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber else {
            throw RuntimeBundleError.corrupt
        }
        return value.int64Value
    }

    private func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let data = try handle.read(upToCount: 8 << 20) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class Runner {
    let root: URL
    let writer: BundleWriter
    let state: StateStore
    let storage: DiskStorageService
    let bundles: RuntimeBundleStore
    let updater: RuntimeUpdateService
    let resolver: RuntimeBundleLaunchPlanResolver
    let sets: [WorkerProfile: BundleSet]

    init(root: URL, f02: URL, f08: URL) async throws {
        self.root = root
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        writer = try BundleWriter(
            root: root.appendingPathComponent("runtime"), f02: f02, f08: f08)
        sets = try writer.makeSets()
        state = try StateStore(root: root.appendingPathComponent("state"))
        storage = try DiskStorageService(
            root: root.appendingPathComponent("storage"), state: state)
        bundles = try RuntimeBundleStore(root: writer.root, trustStore: writer.trust)
        let policies: [String: RuntimeResolverProfilePolicy] = [
            "lean-v1": RuntimeResolverProfilePolicy(
                profile: .lean,
                capabilities: RuntimeHostCapabilities(profileFamily: .lean),
                bootTimeoutSeconds: 30),
            "full-v1": RuntimeResolverProfilePolicy(
                profile: .full,
                capabilities: RuntimeHostCapabilities(
                    profileFamily: .full,
                    additionalArtifactRoles: [
                        "control-base-filesystem", "control-writable-template",
                    ]),
                bootTimeoutSeconds: 90),
        ]
        updater = RuntimeUpdateService(
            state: state, bundles: bundles,
            capabilities: RuntimeHostCapabilityCatalog(values: [
                "lean-v1": policies["lean-v1"]!.capabilities,
                "full-v1": policies["full-v1"]!.capabilities,
            ]))
        resolver = try RuntimeBundleLaunchPlanResolver(
            state: state, bundles: bundles, storage: storage, policies: policies,
            scratchRoot: root.appendingPathComponent("scratch"))
    }

    func run(profile: WorkerProfile, f02: URL, f08: URL) async throws -> ProfileEvidence {
        let set = sets[profile]!
        let vmID = "vm-\(profile.rawValue)"
        let diskID = "disk-\(profile.rawValue)"
        let image = "sha256:" + String(repeating: profile == .lean ? "8" : "9", count: 64)
        for digest in [set.initial, set.update, set.failed, set.unused] {
            try await state.recordArtifact(ArtifactRecord(
                digest: digest, kind: "runtime-bundle",
                relativePath: "runtime/bundles/sha256/\(digest.dropFirst(7))",
                logicalBytes: 1, verifiedAt: timestamp()))
        }
        let source = profile == .lean
            ? f02.appendingPathComponent("writable.ext4")
            : f08.appendingPathComponent("root-8192.ext4")
        let vmDirectory = root.appendingPathComponent("storage/vms/\(vmID)")
        try FileManager.default.createDirectory(
            at: vmDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let writable = vmDirectory.appendingPathComponent("writable.ext4")
        guard clonefile(source.path, writable.path, 0) == 0,
              chmod(writable.path, 0o600) == 0 else {
            throw WorkerError.backend("persistent clone errno \(errno)")
        }
        let initialIdentity = try fileIdentity(writable)
        let capacity = try fileSize(writable)
        _ = try await state.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: spec(profile: profile, digest: set.initial),
            imageDigest: image, runtimeDigest: set.initial,
            profileID: "\(profile.rawValue)-v1", operationID: "create-\(profile.rawValue)",
            createdAt: timestamp()))
        try await state.createDisk(DiskCreation(
            id: diskID, kind: .writable, vmID: vmID,
            relativePath: "vms/\(vmID)/writable.ext4",
            fileIdentity: initialIdentity, capacityBytes: capacity))
        _ = try await state.completeCreation(
            vmID: vmID, operationID: "create-\(profile.rawValue)", completedAt: timestamp())
        let initialBlocked = !(try await state.deleteArtifactIfUnreferenced(digest: set.initial))

        var boots: [BootEvidence] = []
        boots.append(try await boot(profile: profile, vmID: vmID, index: 1))
        try await update(vmID: vmID, target: set.update, rollback: false, operation: "update")
        boots.append(try await boot(profile: profile, vmID: vmID, index: 2))
        try await update(vmID: vmID, target: set.failed, rollback: false, operation: "failed")
        let failed = try await failedBoot(profile: profile, vmID: vmID, index: 3)
        try await update(vmID: vmID, target: set.update, rollback: true, operation: "rollback")
        boots.append(try await boot(profile: profile, vmID: vmID, index: 4))

        let finalSpec = try await state.currentSpec(vmID: vmID)
        let finalDisk = try await state.disk(id: diskID)
        let sentinel = try readSentinel(writable, profile: profile)
        let protected = try await [set.initial, set.update, set.failed].asyncAllSatisfy {
            !(try await state.deleteArtifactIfUnreferenced(digest: $0))
        }
        let unused = try await state.deleteArtifactIfUnreferenced(digest: set.unused)
        if unused {
            try FileManager.default.removeItem(at: writer.root.appendingPathComponent(
                "bundles/sha256/\(set.unused.dropFirst(7))"))
        }
        return ProfileEvidence(
            profile: profile.rawValue, vmID: vmID, imageDigest: image,
            initialRuntimeDigest: set.initial, updateRuntimeDigest: set.update,
            failedRuntimeDigest: set.failed, initialPruneBlocked: initialBlocked,
            successfulBoots: boots, failedGeneration: failed.generation,
            failedState: failed.state, failedDiagnosticsRetained: failed.diagnostics,
            finalGeneration: finalSpec.generation,
            finalRuntimeDigest: finalSpec.runtimeDigest,
            diskIdentityStable: finalDisk.fileIdentity == initialIdentity,
            diskCapacityStable: finalDisk.capacityBytes == capacity,
            sentinel: sentinel, protectedBundles: protected,
            unusedBundlePruned: unused)
    }

    private func boot(
        profile: WorkerProfile, vmID: String, index: Int
    ) async throws -> BootEvidence {
        let runID = "run-\(profile.rawValue)-\(index)"
        let workerID = "worker-\(profile.rawValue)-\(index)"
        let operationID = "start-\(profile.rawValue)-\(index)"
        let run = try await state.beginRun(RunCreation(
            id: runID, vmID: vmID, operationID: operationID,
            ownerInstanceID: workerID, createdAt: timestamp(),
            leases: [RunLease(id: "lease-\(profile.rawValue)-\(index)",
                              diskID: "disk-\(profile.rawValue)")],
            reservations: []))
        let vm = try await state.vm(id: vmID)
        let spec = try await state.currentSpec(vmID: vmID)
        let plan = try await resolver.resolve(WorkerLaunchRequest(vm: vm, run: run, spec: spec))
        let directory = root.appendingPathComponent("boots/\(runID)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let bootstrap = WorkerBootstrap(
            vmId: vmID, runId: runID, workerInstanceId: workerID,
            specGeneration: UInt64(spec.generation), runtimeDigest: spec.runtimeDigest,
            descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
                "event-output": 6, "control-listener": 7,
                "execution-listener": 9, "stream-listener": 10,
            ])
        try write(plan, directory.appendingPathComponent("plan.json"))
        try write(bootstrap, directory.appendingPathComponent("bootstrap.json"))
        let journal = directory.appendingPathComponent("events.jsonl")
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan, journalURL: journal)
        let ready = try await worker.start()
        _ = try await state.markRunReady(
            runID: runID, ownerInstanceID: workerID, completedAt: timestamp())
        _ = try await state.beginStop(LifecycleOperationRequest(
            id: "stop-\(profile.rawValue)-\(index)", vmID: vmID, runID: runID,
            kind: "stop", createdAt: timestamp()))
        let termination = await worker.stop(force: false)
        _ = try await state.confirmLifecycleTermination(
            runID: runID, ownerInstanceID: workerID, at: timestamp(),
            evidence: try JSONEncoder().encode(termination),
            operationID: "stop-\(profile.rawValue)-\(index)", disposition: .stopped)
        let journalData = try Data(contentsOf: journal)
        return BootEvidence(
            generation: spec.generation, runtimeDigest: spec.runtimeDigest,
            ready: ready.phase == .ready,
            persistenceProbe: String(decoding: journalData, as: UTF8.self)
                .contains("persistence-probe-ok"),
            terminationConfirmed: termination.confirmed,
            planRuntimeDigest: plan.runtimeDigest,
            planProfile: plan.profile.rawValue,
            writableDevice: profile == .full
                ? plan.initialFilesystemIdentity.device
                : plan.writableFilesystemIdentity.device,
            writableInode: profile == .full
                ? plan.initialFilesystemIdentity.inode
                : plan.writableFilesystemIdentity.inode,
            writableSize: profile == .full
                ? plan.initialFilesystemIdentity.sizeBytes
                : plan.writableFilesystemIdentity.sizeBytes)
    }

    private func failedBoot(
        profile: WorkerProfile, vmID: String, index: Int
    ) async throws -> (generation: Int64, state: String, diagnostics: Bool) {
        let runID = "run-\(profile.rawValue)-\(index)"
        let workerID = "worker-\(profile.rawValue)-\(index)"
        let operationID = "start-\(profile.rawValue)-\(index)"
        let run = try await state.beginRun(RunCreation(
            id: runID, vmID: vmID, operationID: operationID,
            ownerInstanceID: workerID, createdAt: timestamp(),
            leases: [RunLease(id: "lease-\(profile.rawValue)-\(index)",
                              diskID: "disk-\(profile.rawValue)")],
            reservations: []))
        let vm = try await state.vm(id: vmID)
        let spec = try await state.currentSpec(vmID: vmID)
        let plan = try await resolver.resolve(WorkerLaunchRequest(vm: vm, run: run, spec: spec))
        let directory = root.appendingPathComponent("boots/\(runID)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let bootstrap = WorkerBootstrap(
            vmId: vmID, runId: runID, workerInstanceId: workerID,
            specGeneration: UInt64(spec.generation), runtimeDigest: spec.runtimeDigest,
            descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
                "event-output": 6, "control-listener": 7,
                "execution-listener": 9, "stream-listener": 10,
            ])
        try write(plan, directory.appendingPathComponent("plan.json"))
        try write(bootstrap, directory.appendingPathComponent("bootstrap.json"))
        let journal = directory.appendingPathComponent("events.jsonl")
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan, journalURL: journal)
        do {
            _ = try await worker.start()
            _ = await worker.stop(force: true)
            try IssueFailure.fail("signed nonbootable runtime unexpectedly reached ready")
        } catch let error as IssueFailure {
            throw error
        } catch {
            let observation = await worker.observation()
            guard observation.termination?.confirmed == true else { throw error }
            _ = try await state.confirmLifecycleTermination(
                runID: runID, ownerInstanceID: workerID, at: timestamp(),
                evidence: try JSONEncoder().encode(observation.termination!),
                operationID: operationID, disposition: .failed,
                failureCode: "BOOT_FAILED")
        }
        let stateValue = try await state.vm(id: vmID).observedState.rawValue
        let runValue = try await state.run(id: runID)
        let operation = try await state.operation(id: operationID)
        return (
            spec.generation, stateValue,
            runValue.terminationConfirmedAt != nil
                && operation.errorCode == "BOOT_FAILED"
                && FileManager.default.fileExists(atPath: journal.path))
    }

    private func update(
        vmID: String, target: String, rollback: Bool, operation: String
    ) async throws {
        let spec = try await state.currentSpec(vmID: vmID)
        let input = RuntimeUpdateInput(bundleDigest: target, rollback: rollback)
        let body = Data(("{\"bundleDigest\":\"\(target)\"" +
            (rollback ? ",\"rollback\":true}" : "}")).utf8)
        let receipt = try await updater.accept(
            vmID: vmID, input: input,
            ifMatch: RuntimeUpdateETag.value(vmID: vmID, generation: spec.generation),
            idempotencyKey: "\(vmID)-\(operation)", canonicalRequest: body,
            operationID: "\(operation)-\(vmID)")
        let result = try await updater.resume(operationID: receipt.operationId)
        guard result.state == "succeeded" else {
            throw RuntimeProcessError.process("runtime update did not commit")
        }
    }

    private func readSentinel(_ disk: URL, profile: WorkerProfile) throws -> String {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(disk.path))
        let path = profile == .lean
            ? "/diff/var/lib/koala/runtime-persistence-v1"
            : "/var/lib/koala/runtime-persistence-v1"
        let data = try reader.readFile(at: FilePath(path), count: 128)
        return String(decoding: data, as: UTF8.self)
    }

    private func spec(profile: WorkerProfile, digest: String) -> Data {
        let cpu = profile == .lean ? 1 : 2
        let memory = profile == .lean ? 384 : 1024
        let disk = profile == .lean ? 1024 : 8192
        let text = "{\"image\":{\"kind\":\"oci\",\"platform\":\"linux/arm64\","
            + "\"reference\":\"c10c\"},\"labels\":{\"evidence\":\"c10c\"},"
        let more = "\"mode\":\"environment\",\"name\":\"c10c\","
            + "\"profile\":\"\(profile.rawValue)\",\"resources\":{"
        let rest = "\"diskMiB\":\(disk),\"memoryMiB\":\(memory),\"vcpus\":\(cpu)},"
            + "\"runtime\":{\"bundleDigest\":\"\(digest)\"}}"
        return Data((text + more + rest).utf8)
    }

    private func fileIdentity(_ url: URL) throws -> String {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw RuntimeBundleError.corrupt }
        return "v1:\(value.st_dev):\(value.st_ino):" +
            "\(value.st_birthtimespec.tv_sec):\(value.st_birthtimespec.tv_nsec)"
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw RuntimeBundleError.corrupt }
        return Int64(value.st_size)
    }

    private func write<T: Encodable>(_ value: T, _ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value); data.append(0x0a)
        try data.write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

private enum IssueFailure: Error {
    case unexpected(String)
    static func fail(_ message: String) throws -> Never { throw unexpected(message) }
}

private extension Array {
    func asyncAllSatisfy(
        _ predicate: (Element) async throws -> Bool
    ) async rethrows -> Bool {
        for element in self where try await !predicate(element) { return false }
        return true
    }
}

private func timestamp() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 6,
                  arguments[0] == "suite", arguments[1] == "--root",
                  arguments[3] == "--f02", arguments[5].hasPrefix("--f08=") else {
                throw RuntimeProcessError.invalidConfiguration("fixture arguments")
            }
            let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
            let f02 = URL(fileURLWithPath: arguments[4], isDirectory: true)
            let f08 = URL(fileURLWithPath: String(arguments[5].dropFirst(6)), isDirectory: true)
            let runner = try await Runner(root: root, f02: f02, f08: f08)
            let report = FixtureReport(
                schemaVersion: 1,
                publicKeyBase64: runner.writer.key.publicKey.rawRepresentation
                    .base64EncodedString(),
                profiles: [
                    try await runner.run(profile: .lean, f02: f02, f08: f08),
                    try await runner.run(profile: .full, f02: f02, f08: f08),
                ])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(report); data.append(0x0a)
            try data.write(to: root.appendingPathComponent("report.json"))
            FileHandle.standardOutput.write(data)
        } catch {
            FileHandle.standardError.write(Data("koala-runtime-resolver-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
