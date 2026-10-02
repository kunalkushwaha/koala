import Foundation
import Testing

@testable import KoalaF09Core

@Test func archivePathsRejectEscapesAndAbsoluteNames() throws {
  for path in ["", "/etc/passwd", "../escape", "a/../escape", "a//b", "./a"] {
    #expect(throws: (any Error).self) { try F09Extractor.validate(path: path) }
  }
  #expect(try F09Extractor.validate(path: "a/b.txt") == ["a", "b.txt"])
}

@Test func descriptorInventoryFindsStandardStreams() {
  let descriptors = F09Spawner.openDescriptors()
  #expect(descriptors.contains(0))
  #expect(descriptors.contains(1))
  #expect(descriptors.contains(2))
}

@Test func reportsCompareExpectedAndActualAuthority() {
  #expect(F09Probe(name: "x", expected: "denied", actual: "denied").passed)
  #expect(!F09Probe(name: "x", expected: "denied", actual: "allowed").passed)
}

@Test func reportFixesSelectedSandboxAndDistributionGate() {
  let role = F09RoleReport(role: "r", pid: 1, openDescriptors: [], probes: [])
  let worker = F09WorkerReport(
    pid: 1, openDescriptors: [], probes: [], vmBooted: true,
    vsockControlWorked: true, virtioFSWorked: true)
  let report = F09Report(
    worker: worker, network: role, extractor: role, positiveControls: [],
    helperEOFRevoked: true, freshSessionUsedNewDescriptors: true, binarySHA256: [:])
  #expect(report.sandboxMechanism == "Seatbelt-per-run")
  #expect(report.distributionIdentityGate == "unavailable")
  #expect(report.parentCanariesHeldAcrossSpawns)
  #expect(report.workerCandidates["AppSandbox-inherited-descriptors"] == "rejected")
  #expect(report.workerCandidates["Seatbelt-per-run"] == "passed")
}

@Test func seatbeltProfileIsDenyDefaultAndEscapesExactGrantPaths() throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("koala-f09-profile-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let worker = root.appendingPathComponent("Worker \"quoted\".app/Contents/MacOS/worker\\name")
  let readOnly = root.appendingPathComponent("share-ro")
  let writable = root.appendingPathComponent("share-rw")
  let temporary = root.appendingPathComponent("tmp")
  for directory in [worker.deletingLastPathComponent(), readOnly, writable, temporary] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }
  let files = ["kernel", "init", "base", "writable", "boot.log"].map {
    root.appendingPathComponent($0)
  }
  try Data("worker".utf8).write(to: worker)
  for file in files { try Data("fixture".utf8).write(to: file) }

  let profile = try F09SeatbeltProfile.make(
    workerExecutable: worker, kernel: files[0], initialFilesystem: files[1],
    baseFilesystem: files[2], writableDisk: files[3], bootLog: files[4],
    readOnlyShare: readOnly, writableShare: writable, temporaryDirectory: temporary)
  #expect(profile.text.contains("(deny default)"))
  #expect(!profile.text.contains("(allow default)"))
  #expect(profile.text.contains("Worker \\\"quoted\\\".app"))
  #expect(profile.text.contains("worker\\\\name"))
  #expect(profile.text.contains("com.apple.virtualization.extension.fuse"))
  #expect(profile.text.contains("com.apple.app-sandbox.read-write"))
}

@Test func seatbeltProfileRejectsSymlinkGrantRoot() throws {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("koala-f09-symlink-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let worker = root.appendingPathComponent("Worker.app/Contents/MacOS/worker")
  let actual = root.appendingPathComponent("actual-share")
  let linked = root.appendingPathComponent("linked-share")
  let writable = root.appendingPathComponent("share-rw")
  let temporary = root.appendingPathComponent("tmp")
  for directory in [worker.deletingLastPathComponent(), actual, writable, temporary] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }
  try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: actual)
  let files = ["kernel", "init", "base", "writable", "boot.log"].map {
    root.appendingPathComponent($0)
  }
  try Data("worker".utf8).write(to: worker)
  for file in files { try Data("fixture".utf8).write(to: file) }

  #expect(throws: (any Error).self) {
    try F09SeatbeltProfile.make(
      workerExecutable: worker, kernel: files[0], initialFilesystem: files[1],
      baseFilesystem: files[2], writableDisk: files[3], bootLog: files[4],
      readOnlyShare: linked, writableShare: writable, temporaryDirectory: temporary)
  }
}
