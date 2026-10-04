import Darwin
import Foundation
import Testing
@_spi(Testing) @testable import KoalaWorker

private func canonicalTemporaryDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w05b1-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(base.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

private func share(_ url: URL, destination: String = "/src") throws -> WorkerShareDirectory {
    var status = stat()
    guard lstat(url.path, &status) == 0 else { throw POSIXError(.ENOENT) }
    return WorkerShareDirectory(
        path: url.path, device: UInt64(UInt32(bitPattern: status.st_dev)),
        inode: status.st_ino, destination: destination, readOnly: true)
}

@Test func workerAcceptsOnlyTheAuthorizedShareIdentity() throws {
    let root = try canonicalTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let authorized = try share(source)
    try ContainerizationVZBackend.verifyShare(authorized)

    // A symlinked path, a non-canonical alias and a replaced directory fail.
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    #expect(throws: WorkerError.self) {
        try ContainerizationVZBackend.verifyShare(WorkerShareDirectory(
            path: link.path, device: authorized.device, inode: authorized.inode,
            destination: "/src", readOnly: true))
    }
    #expect(throws: WorkerError.self) {
        try ContainerizationVZBackend.verifyShare(WorkerShareDirectory(
            path: source.path + "/.", device: authorized.device, inode: authorized.inode,
            destination: "/src", readOnly: true))
    }
    try FileManager.default.moveItem(at: source, to: root.appendingPathComponent("away"))
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    #expect(throws: WorkerError.self) { try ContainerizationVZBackend.verifyShare(authorized) }
}

@Test func plansWithSharesUseSchemaFour() {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    func plan(shares: [WorkerShareDirectory], volumes: [WorkerVolumeFilesystem]) -> WorkerLaunchPlan {
        WorkerLaunchPlan(
            profile: .lean, runtimeDigest: "sha256:x", kernelPath: "/k", kernelIdentity: identity,
            initialFilesystemPath: "/i", initialFilesystemIdentity: identity,
            rootFilesystemPath: "/r", rootFilesystemIdentity: identity,
            writableFilesystemPath: "/w", writableFilesystemIdentity: identity,
            volumeFilesystems: volumes, shareDirectories: shares)
    }
    let directory = WorkerShareDirectory(
        path: "/s", device: 1, inode: 2, destination: "/src", readOnly: true)
    let volume = WorkerVolumeFilesystem(
        path: "/v", identity: identity, destination: "/data", readOnly: false)
    #expect(plan(shares: [], volumes: []).schemaVersion == 2)
    #expect(plan(shares: [], volumes: [volume]).schemaVersion == 3)
    #expect(plan(shares: [directory], volumes: []).schemaVersion == 4)
    #expect(plan(shares: [directory], volumes: [volume]).schemaVersion == 4)
    #expect(plan(shares: [], volumes: []).shareDirectories == nil)
}
