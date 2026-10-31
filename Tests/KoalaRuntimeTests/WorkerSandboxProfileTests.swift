import KoalaSystem
import Foundation
import KoalaCore
@testable import KoalaRuntime
import KoalaWorker
import Testing

private struct ProfileFixture {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w05a2-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(base.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
        root = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    func file(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)))
        return url
    }

    func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func plan(profile: WorkerProfile, volumes: [WorkerVolumeFilesystem] = []) throws
        -> WorkerLaunchPlan
    {
        let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
        return WorkerLaunchPlan(
            profile: profile, runtimeDigest: "sha256:" + String(repeating: "a", count: 64),
            kernelPath: try file("blobs/kernel").path, kernelIdentity: identity,
            initialFilesystemPath: try file(profile == .lean ? "blobs/init" : "vm/private").path,
            initialFilesystemIdentity: identity,
            rootFilesystemPath: try file("scratch/root").path, rootFilesystemIdentity: identity,
            writableFilesystemPath: try file("vm/writable").path,
            writableFilesystemIdentity: identity, volumeFilesystems: volumes)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// The literal lines inside the first `(allow <operations>` block.
private func block(_ text: String, opening: String) -> [String] {
    let lines = text.components(separatedBy: "\n")
    guard let start = lines.firstIndex(of: opening) else { return [] }
    var result: [String] = []
    for line in lines[(start + 1)...] {
        guard line.hasPrefix("  (literal ") || line.hasPrefix("  (subpath ") else { break }
        result.append(line)
        if line.hasSuffix("))") { break }
    }
    return result
}

@Test func profileClassifiesImagesByHypervisorAccess() throws {
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let roVolume = try fixture.file("volumes/ro")
    let rwVolume = try fixture.file("volumes/rw")
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    let lean = try fixture.plan(profile: .lean, volumes: [
        WorkerVolumeFilesystem(path: roVolume.path, identity: identity, destination: "/ro", readOnly: true),
        WorkerVolumeFilesystem(path: rwVolume.path, identity: identity, destination: "/rw", readOnly: false),
    ])
    let run = try fixture.directory("runtime/run-1")
    let worker = try fixture.file("bin/worker")
    let text = try WorkerSandboxProfile.make(
        executable: worker, plan: lean, runDirectory: run, shares: []).text

    #expect(text.hasPrefix("(version 1)\n(deny default)\n(import \"system.sb\")\n"))
    let readOnly = block(text, opening: "(allow file-read* file-test-existence").joined()
    let writable = block(text, opening: "(allow file-read* file-write-data file-test-existence").joined()
    for path in [lean.kernelPath, lean.initialFilesystemPath, roVolume.path] {
        #expect(readOnly.contains(path) && !writable.contains(path), "\(path)")
    }
    // Containerization attaches the container rootfs writable; the resolver
    // supplies a per-run clone, so only that clone is writable.
    for path in [lean.rootFilesystemPath, lean.writableFilesystemPath, rwVolume.path] {
        #expect(writable.contains(path) && !readOnly.contains(path), "\(path)")
    }
    #expect(text.contains("(allow file-read* file-write* file-test-existence (subpath \"\(run.path)\"))"))
    #expect(text.contains("(allow file-read-metadata (literal \"\(run.deletingLastPathComponent().path)\"))"))
    #expect(text.contains("(allow process-exec (literal \"\(worker.path)\"))"))
    // No network, no Keychain service, no home-wide rule.
    #expect(!text.contains("network") && !text.contains("SecurityServer"))
    #expect(!text.contains("(subpath \"\(FileManager.default.homeDirectoryForCurrentUser.path)\")"))

    let full = try fixture.plan(profile: .full)
    let fullText = try WorkerSandboxProfile.make(
        executable: worker, plan: full, runDirectory: run, shares: []).text
    let fullWritable = block(fullText, opening: "(allow file-read* file-write-data file-test-existence").joined()
    #expect(fullWritable.contains(full.initialFilesystemPath))
}

@Test func profileGrantsSharesAtTheirRecordedAccessOnly() throws {
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let plan = try fixture.plan(profile: .lean)
    let source = try fixture.directory("host/source")
    let output = try fixture.directory("host/output")
    let grants = try ShareGrantAuthorizer.authorize([
        ShareGrantRequest(source: source.path, destination: "/src", readOnly: true),
        ShareGrantRequest(source: output.path, destination: "/out", readOnly: false),
    ], koalaRoots: [], at: "2026-10-04T00:00:00.000Z")
    let text = try WorkerSandboxProfile.make(
        executable: try fixture.file("bin/worker"), plan: plan,
        runDirectory: try fixture.directory("runtime/run"), shares: grants).text
    #expect(text.contains(
        "(allow file-read* file-test-existence (subpath \"\(source.path)\"))"))
    #expect(!text.contains("file-write* file-test-existence (subpath \"\(source.path)\")"))
    #expect(text.contains(
        "(allow file-read* file-write* file-test-existence (subpath \"\(output.path)\"))"))
    #expect(text.contains("(extension-class \"com.apple.app-sandbox.read\")\n  (subpath \"\(source.path)\")"))
    #expect(text.contains("\"com.apple.app-sandbox.read-write\")\n  (subpath \"\(output.path)\")"))
    #expect(!text.contains("(subpath \"\(fixture.root.appendingPathComponent("host").path)\")"))
}

@Test func profileRejectsUnsafeResourcesAndEscapesLiterals() throws {
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let plan = try fixture.plan(profile: .lean)
    let worker = try fixture.file("bin/worker")
    let run = try fixture.directory("runtime/run")

    // A share recorded through a symlink is not canonical.
    let real = try fixture.directory("host/real")
    let link = fixture.root.appendingPathComponent("host/link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let aliased = ShareGrantRecord(
        sourcePath: link.path, destination: "/x", readOnly: true, device: 1, inode: 1,
        ownerUID: getuid(), mode: 0o40700, authorizedAt: "t")
    #expect(throws: WorkerSandboxError.self) {
        _ = try WorkerSandboxProfile.make(
            executable: worker, plan: plan, runDirectory: run, shares: [aliased])
    }
    // A file where a directory is required, and a missing image.
    #expect(throws: WorkerSandboxError.self) {
        _ = try WorkerSandboxProfile.make(
            executable: worker, plan: plan, runDirectory: worker, shares: [])
    }
    try FileManager.default.removeItem(atPath: plan.kernelPath)
    #expect(throws: WorkerSandboxError.self) {
        _ = try WorkerSandboxProfile.make(
            executable: worker, plan: plan, runDirectory: run, shares: [])
    }
    #expect(WorkerSandboxProfile.literal("a\"b\\c\nd") == "\"a\\\"b\\\\c\\nd\"")
}

@Test func profileWriteIsExclusiveOwnerOnlyAndDigestBound() throws {
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let profile = try WorkerSandboxProfile.make(
        executable: try fixture.file("bin/worker"), plan: try fixture.plan(profile: .lean),
        runDirectory: try fixture.directory("runtime/run"), shares: [])
    let url = fixture.root.appendingPathComponent("sandbox.sb")
    let digest = try profile.write(to: url)
    #expect(digest == profile.sha256 && digest.count == 64)
    var status = stat()
    #expect(lstat(url.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
    #expect(try String(contentsOf: url, encoding: .utf8) == profile.text)
    #expect(throws: WorkerSandboxError.self) { _ = try profile.write(to: url) }
}

@Test func diskAttachmentsMatchHypervisorAccess() throws {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    let lean = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:x", kernelPath: "/k", kernelIdentity: identity,
        initialFilesystemPath: "/i", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/r", rootFilesystemIdentity: identity,
        controlFilesystemPath: "/c", controlFilesystemIdentity: identity,
        writableFilesystemPath: "/w", writableFilesystemIdentity: identity,
        volumeFilesystems: [WorkerVolumeFilesystem(
            path: "/v", identity: identity, destination: "/d", readOnly: true)])
    #expect(lean.diskAttachments.map { "\($0.path):\($0.readOnly)" }
        == ["/i:true", "/r:false", "/w:false", "/c:true", "/v:true"])
    let full = WorkerLaunchPlan(
        profile: .full, runtimeDigest: "sha256:x", kernelPath: "/k", kernelIdentity: identity,
        initialFilesystemPath: "/i", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/r", rootFilesystemIdentity: identity,
        writableFilesystemPath: "/w", writableFilesystemIdentity: identity)
    #expect(full.diskAttachments.map(\.readOnly) == [false, false, false])
}

@Test func scratchRemoverDeletesOnlyKnownClonesWithoutFollowingLinks() throws {
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let root = try fixture.directory("scratch")
    let outside = try fixture.file("outside/keep.ext4")
    // A normal run directory with the three known clones.
    for name in RunScratchRemover.knownNames { _ = try fixture.file("scratch/run-a/\(name)") }
    #expect(RunScratchRemover.remove(root: root, runID: "run-a"))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("run-a").path))
    // A known name that is a symlink is not followed, and an unexpected entry
    // keeps the directory in place.
    _ = try fixture.directory("scratch/run-b")
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("run-b/runtime-root.ext4").path,
        withDestinationPath: outside.path)
    _ = try fixture.file("scratch/run-b/unexpected.bin")
    #expect(!RunScratchRemover.remove(root: root, runID: "run-b"))
    #expect(FileManager.default.fileExists(atPath: outside.path))
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("run-b/unexpected.bin").path))
    // A run directory that is itself a symlink is never entered.
    let elsewhere = try fixture.directory("elsewhere")
    _ = try fixture.file("elsewhere/workload-root.ext4")
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("run-c"), withDestinationURL: elsewhere)
    #expect(!RunScratchRemover.remove(root: root, runID: "run-c"))
    #expect(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("workload-root.ext4").path))
    // Missing directories count as removed; invalid identities are refused.
    #expect(RunScratchRemover.remove(root: root, runID: "run-absent"))
    #expect(!RunScratchRemover.remove(root: root, runID: "../outside"))
    #expect(Set(RunScratchRemover.runIDs(root: root)) == ["run-b", "run-c"])
}

@Test func runDirectoryRemoverDeletesOnlyTheRuntimesFilesItsTmpAndTheHypervisorDirectory() throws {
    // C18: a terminated run's directory under the runtime root.
    let fixture = try ProfileFixture(); defer { fixture.remove() }
    let root = try fixture.directory("koala/run")
    let outside = try fixture.file("outside/keep.json")
    for name in RunDirectoryRemover.knownNames where !name.hasSuffix(".sock") {
        _ = try fixture.file("koala/run/run-a/\(name)")
    }
    #if os(Linux)
    // A real socket among the files (Linux: a short enough temporary path).
    let socketPath = root.appendingPathComponent("run-a/control.sock").path
    let listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        socketPath.utf8CString.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(buffer.count))) }
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    close(listener)
    #expect(bound == 0, "a real socket among the files")
    #endif
    let layout = try RuntimeLayout(root: root, runID: "run-a")
    // The worker's TMPDIR, with nested files and a link out (unlinked, not followed).
    _ = try fixture.file("koala/run/run-a/tmp/a/b/scratch.bin")
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("run-a/tmp/out").path, withDestinationPath: outside.deletingLastPathComponent().path)
    // A killed worker's hypervisor directory: its launchers and the VM's sockets.
    try FileManager.default.createDirectory(at: layout.hypervisorDirectory.appendingPathComponent("bin"),
                                            withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: layout.hypervisorDirectory.appendingPathComponent("bin/cloud-hypervisor").path, contents: Data())
    try FileManager.default.createDirectory(at: layout.hypervisorDirectory.appendingPathComponent("VM-ID"),
                                            withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: layout.hypervisorDirectory.appendingPathComponent("VM-ID/api.sock").path, contents: Data())
    #expect(RunDirectoryRemover.remove(root: root, runID: "run-a"))
    #expect(!FileManager.default.fileExists(atPath: layout.directory.path))
    #expect(!FileManager.default.fileExists(atPath: layout.hypervisorDirectory.path), "the hypervisor directory, from the runtime root")
    // A fault build's marker (or anything unexpected) keeps the directory and
    // that entry; a known name that is a symlink is not followed.
    _ = try fixture.file("koala/run/run-b/plan.json")
    _ = try fixture.file("koala/run/run-b/fault-marker.json")
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("run-b/process.json").path, withDestinationPath: outside.path)
    #expect(!RunDirectoryRemover.remove(root: root, runID: "run-b"))
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("run-b/fault-marker.json").path))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("run-b/plan.json").path))
    #expect(FileManager.default.fileExists(atPath: outside.path))
    #expect(FileManager.default.fileExists(atPath: outside.path), "a link in tmp is not followed")
    // A run directory that is a symlink is never entered.
    let elsewhere = try fixture.directory("elsewhere")
    _ = try fixture.file("elsewhere/plan.json")
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("run-c"), withDestinationURL: elsewhere)
    #expect(!RunDirectoryRemover.remove(root: root, runID: "run-c"))
    #expect(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("plan.json").path))
    #expect(RunDirectoryRemover.remove(root: root, runID: "run-absent"))
    #expect(!RunDirectoryRemover.remove(root: root, runID: "../outside"))
    #expect(Set(RunDirectoryRemover.runIDs(root: root)) == ["run-b", "run-c"])
}
