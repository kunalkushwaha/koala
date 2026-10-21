import Foundation
import KoalaSystem
import KoalaConfiguration
@_spi(Testing) import KoalaCore
import KoalaStorage
import Testing
@_spi(Testing) @testable import KoalaJobs

private let volumeObservedAt = "2026-10-04T00:00:00.000Z"

private struct ProductionVolumeFixture {
    let root: URL
    let state: StateStore
    let storage: DiskStorageService
    let volume: DiskSnapshot
    let request: VMVolume

    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03c2c2b1-job-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        state = try StateStore(root: root.appendingPathComponent("state"))
        storage = try DiskStorageService(
            root: root.appendingPathComponent("storage"), state: state)
        let operationID = UUID().uuidString.lowercased()
        _ = try await state.acceptOperation(OperationAcceptance(
            id: operationID, kind: "volume.create", createdAt: volumeObservedAt))
        volume = try await storage.createVolume(
            id: UUID().uuidString.lowercased(), name: "data",
            capacityBytes: 128 * 1_048_576, operationID: operationID).disk
        request = try #require(ConfigurationParser.validateVMSpec(Data("""
        {"name":"volume-job","mode":"job","image":{"kind":"oci","reference":"fixture","platform":"\(HostPlatform.guest)"},"process":{"entrypoint":["/bin/true"]},"volumes":[{"name":"data","destination":"/data","readOnly":false}]}
        """.utf8)).spec.volumes.first)
    }

    func createVM(id: String) async throws -> String {
        let spec = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"volume-job","mode":"job","image":{"kind":"oci","reference":"fixture","platform":"\(HostPlatform.guest)"},"process":{"entrypoint":["/bin/true"]},"volumes":[{"name":"data","destination":"/data","readOnly":false}]}
        """.utf8))
        let operationID = UUID().uuidString.lowercased()
        _ = try await state.createVM(VMCreation(
            id: id, name: "volume-job", mode: .job, cleanupPolicy: .remove,
            normalizedSpec: spec.canonicalData,
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            runtimeDigest: "sha256:" + String(repeating: "b", count: 64),
            profileID: "lean", operationID: operationID,
            createdAt: volumeObservedAt))
        return operationID
    }
}

@Test func productionVolumeResolutionBindsReadyIdentityAndRejectsUnavailableInputs() async throws {
    let fixture = try await ProductionVolumeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let runID = UUID().uuidString.lowercased()
    let resolved = try await OCIProductionJobArtifactResolver.resolveVolumes(
        [fixture.request], state: fixture.state,
        vmID: UUID().uuidString.lowercased(), runID: runID)
    let volume = try #require(resolved.first)
    #expect(volume.diskID == fixture.volume.id)
    #expect(volume.name == "data" && volume.destination == "/data" && !volume.readOnly)
    #expect(volume.fileIdentity == fixture.volume.fileIdentity)
    #expect(volume.capacityBytes == fixture.volume.capacityBytes)
    let leases = LocalProductionJobComponents.runLeases(
        runID: runID, writableDiskID: "private", volumes: resolved)
    #expect(leases.map(\.diskID) == ["private", fixture.volume.id])
    #expect(Set(leases.map(\.id)).count == 2)

    await #expect(throws: ProductionJobComponentError.definite(
        "JOB_VOLUMES_UNAVAILABLE")) {
        _ = try await OCIProductionJobArtifactResolver.resolveVolumes(
            [fixture.request, fixture.request], state: fixture.state,
            vmID: UUID().uuidString.lowercased(), runID: runID)
    }
    let missing = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"missing","mode":"job","image":{"kind":"oci","reference":"fixture","platform":"\(HostPlatform.guest)"},"process":{"entrypoint":["/bin/true"]},"volumes":[{"name":"missing","destination":"/data","readOnly":false}]}
    """.utf8)).spec.volumes
    await #expect(throws: ProductionJobComponentError.definite(
        "JOB_VOLUMES_UNAVAILABLE")) {
        _ = try await OCIProductionJobArtifactResolver.resolveVolumes(
            missing, state: fixture.state,
            vmID: UUID().uuidString.lowercased(), runID: runID)
    }
}

@Test func productionVolumeAttachmentIsIdempotentAndImmutable() async throws {
    let fixture = try await ProductionVolumeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let vmID = UUID().uuidString.lowercased()
    _ = try await fixture.createVM(id: vmID)
    await #expect(throws: ProductionJobComponentError.definite(
        "JOB_VOLUMES_UNAVAILABLE")) {
        _ = try await OCIProductionJobArtifactResolver.resolveVolumes(
            [fixture.request], state: fixture.state, vmID: vmID,
            runID: UUID().uuidString.lowercased())
    }
    let resolved = try await OCIProductionJobArtifactResolver.resolveVolumes(
        [fixture.request], state: fixture.state,
        vmID: UUID().uuidString.lowercased(),
        runID: UUID().uuidString.lowercased())

    try await LocalProductionJobComponents.ensureVolumeAttachments(
        state: fixture.state, storage: fixture.storage,
        vmID: vmID, volumes: resolved)
    let replayed = try await OCIProductionJobArtifactResolver.resolveVolumes(
        [fixture.request], state: fixture.state, vmID: vmID,
        runID: UUID().uuidString.lowercased())
    #expect(replayed == resolved)
    try await LocalProductionJobComponents.ensureVolumeAttachments(
        state: fixture.state, storage: fixture.storage,
        vmID: vmID, volumes: resolved)
    let attachment = try #require(
        try await fixture.state.disk(id: fixture.volume.id).attachments.first)
    #expect(attachment.vmID == vmID && attachment.destination == "/data")
    #expect(!attachment.readOnly)

    let changed = JobResolvedVolume(
        diskID: resolved[0].diskID, name: resolved[0].name,
        destination: resolved[0].destination, readOnly: true,
        capacityBytes: resolved[0].capacityBytes,
        fileIdentity: resolved[0].fileIdentity)
    await #expect(throws: ProductionJobComponentError.identityConflict) {
        try await LocalProductionJobComponents.ensureVolumeAttachments(
            state: fixture.state, storage: fixture.storage,
            vmID: vmID, volumes: [changed])
    }
}

@Test func productionVolumeResolutionRejectsForeignLiveLease() async throws {
    let fixture = try await ProductionVolumeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let vmID = UUID().uuidString.lowercased()
    let createOperationID = try await fixture.createVM(id: vmID)
    _ = try await fixture.state.completeCreation(
        vmID: vmID,
        operationID: createOperationID,
        completedAt: volumeObservedAt)
    let foreignRun = UUID().uuidString.lowercased()
    _ = try await fixture.state.beginRun(RunCreation(
        id: foreignRun, vmID: vmID,
        operationID: UUID().uuidString.lowercased(), ownerInstanceID: "foreign",
        createdAt: volumeObservedAt,
        leases: [RunLease(id: UUID().uuidString.lowercased(), diskID: fixture.volume.id)],
        reservations: []))

    await #expect(throws: ProductionJobComponentError.definite(
        "JOB_VOLUMES_UNAVAILABLE")) {
        _ = try await OCIProductionJobArtifactResolver.resolveVolumes(
            [fixture.request], state: fixture.state,
            vmID: UUID().uuidString.lowercased(),
            runID: UUID().uuidString.lowercased())
    }
    #expect(try await OCIProductionJobArtifactResolver.resolveVolumes(
        [fixture.request], state: fixture.state,
        vmID: UUID().uuidString.lowercased(), runID: foreignRun).count == 1)
}
