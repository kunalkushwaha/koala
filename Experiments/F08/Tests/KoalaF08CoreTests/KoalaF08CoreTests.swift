import Containerization
import Foundation
import Testing

@testable import KoalaF08Core

private let manifest = F08Manifest(
  catalogID: F08Compatibility.catalogID,
  ubuntuReference: "docker.io/library/ubuntu:24.04",
  ubuntuDigest: F08Compatibility.ubuntuDigest,
  systemdVersion: "255.4-1ubuntu8.17",
  dockerVersion: "5:29.8.2-1~ubuntu.24.04~noble",
  containerdVersion: "2.3.6-1~ubuntu.24.04~noble",
  buildxVersion: "0.37.1-1~ubuntu.24.04~noble",
  adapterCommit: F08Compatibility.adapterCommit,
  kernelSourceSHA256: F08Compatibility.kernelSourceSHA256,
  kernelConfigSHA256: F08Compatibility.kernelConfigSHA256,
  kernelSHA256: F08Compatibility.kernelSHA256,
  vminitdSHA256: String(repeating: "b", count: 64),
  vmexecSHA256: String(repeating: "c", count: 64),
  rootTarSHA256: String(repeating: "d", count: 64),
  packageLockSHA256: String(repeating: "e", count: 64),
  disks: [
    F08DiskArtifact(diskMiB: 8192, file: "root-8192.ext4", sha256: "8"),
    F08DiskArtifact(diskMiB: 12288, file: "root-12288.ext4", sha256: "12"),
  ]
)

@Test func curatedFullArm64PairIsAccepted() throws {
  try F08Compatibility.validate(manifest: manifest)
}

@Test func arbitraryCatalogFullPairIsRejected() {
  #expect(throws: F08Error.self) {
    try F08Compatibility.validate(manifest: manifest, requestedCatalogID: "oci:ubuntu:latest")
  }
}

@Test func leanOrWrongArchitecturePairIsRejected() {
  #expect(throws: F08Error.self) {
    try F08Compatibility.validate(manifest: manifest, requestedProfile: "lean")
  }
  #expect(throws: F08Error.self) {
    try F08Compatibility.validate(manifest: manifest, requestedPlatform: "linux/amd64")
  }
}

@Test func probeDirectionsAreStrict() {
  #expect(F08Probe(name: "ok", expected: "success", exitCode: 0, stdout: "", stderr: "").passed)
  #expect(F08Probe(name: "deny", expected: "failure", exitCode: 1, stdout: "", stderr: "").passed)
  #expect(!F08Probe(name: "wrong", expected: "failure", exitCode: 0, stdout: "", stderr: "").passed)
}

@Test func defaultSelectionRequiresHeadroomAndDiskMargin() {
  let headroom: UInt64 = 256 * 1024
  let diskMargin: UInt64 = 2 * 1024 * 1024 * 1024
  let accepted = F08DefaultSelection.qualifies(
    memoryMiB: 1024, minimumAvailableKiB: headroom,
    guestFreeBytes: diskMargin, workflowPassed: true)
  let lowMemory = F08DefaultSelection.qualifies(
    memoryMiB: 1024, minimumAvailableKiB: headroom - 1,
    guestFreeBytes: diskMargin, workflowPassed: true)
  let lowDisk = F08DefaultSelection.qualifies(
    memoryMiB: 1024, minimumAvailableKiB: headroom,
    guestFreeBytes: diskMargin - 1, workflowPassed: true)
  #expect(accepted)
  #expect(!lowMemory)
  #expect(!lowDisk)
}

#if os(macOS)
  @Test func hostCommandUsesStaticControlRootChroot() {
    let arguments = F08Guest.hostCommandArguments("printf ready")
    #expect(arguments.prefix(3) == ["/bin/busybox", "chroot", "/host"])
    #expect(arguments.suffix(3) == ["/usr/local/sbin/koala-host-exec", "client", "printf ready"])
  }

  @Test func vmmAdapterRestoresReadOnlyControlBase() {
    let base = Containerization.Mount.block(
      format: "ext4", source: "/tmp/f08-control-base.ext4", destination: "/")
    let writable = Containerization.Mount.block(
      format: "ext4", source: "/tmp/f08-control-writable.ext4", destination: "/")
    let configuration = VMConfiguration(
      cpus: 2, memoryInBytes: 1024 * 1024 * 1024,
      interfaces: [], mountsByID: ["f08": [base, writable]])
    let augmented = F08VMM.augment(configuration)
    #expect(augmented.mountsByID["f08"]?[0].options.contains("ro") == true)
    #expect(augmented.mountsByID["f08"]?[1].options.contains("ro") == false)
  }
#endif
