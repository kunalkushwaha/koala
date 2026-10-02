import Containerization
import ContainerizationExtras
import Foundation
import Testing
@preconcurrency import Virtualization

@testable import KoalaF02Core

private let validManifest = F02CompatibilityManifest(
  vminitReference: "vminit",
  vminitDigest: "sha256:init",
  baseReference: "alpine",
  baseDigest: "sha256:base",
  kernelSHA256: "kernel",
  initSHA256: "init",
  baseSHA256: "base",
  writableSHA256: "writable"
)

@Test func negotiatesPinnedMapping() throws {
  let runID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
  let hello = try F02Compatibility.negotiate(
    manifest: validManifest,
    runID: runID,
    nonce: "nonce"
  )
  #expect(hello.runID == runID)
  #expect(hello.nonce == "nonce")
  #expect(hello.protocolMajor == 1)
  #expect(hello.upstreamService == "com.apple.containerization.sandbox.v3")
  #expect(hello.features == ["exec", "exit-status", "persistent-overlay", "prepare"])
}

@Test func rejectsWrongProtocolBeforeBoot() {
  #expect(throws: F02CompatibilityError.self) {
    try F02Compatibility.negotiate(manifest: validManifest, requestedMajor: 2)
  }
}

@Test func rejectsWrongAdapterBeforeBoot() {
  let bad = F02CompatibilityManifest(
    adapterCommit: "unreviewed",
    vminitReference: "vminit",
    vminitDigest: "sha256:init",
    baseReference: "alpine",
    baseDigest: "sha256:base",
    kernelSHA256: "kernel",
    initSHA256: "init",
    baseSHA256: "base",
    writableSHA256: "writable"
  )
  #expect(throws: F02CompatibilityError.self) {
    try F02Compatibility.negotiate(manifest: bad)
  }
}

@Test func boundedBufferKeepsTail() {
  let buffer = F02BoundedBuffer(limit: 5)
  buffer.append(Data("abc".utf8))
  buffer.append(Data("defg".utf8))
  #expect(String(decoding: buffer.snapshot, as: UTF8.self) == "cdefg")
  #expect(buffer.discardedBytes == 2)
}

@Test func deviceManifestHasRequiredIsolationShape() {
  let devices = F02DeviceManifest()
  #expect(devices.blockDevices == ["init-read-only", "base-read-only", "overlay-read-write"])
  #expect(devices.traditionalMemoryBalloon)
  #expect(devices.networkDeviceCount == 0)
}

@Test func vmmAugmentationEnforcesReadOnlyBaseAndBalloon() throws {
  let base = Containerization.Mount.block(
    format: "ext4",
    source: "/tmp/base.ext4",
    destination: "/"
  )
  let writable = Containerization.Mount.block(
    format: "ext4",
    source: "/tmp/writable.ext4",
    destination: "/"
  )
  let input = VMConfiguration(
    interfaces: [],
    mountsByID: ["fixture": [base, writable]]
  )
  let result = F02VMM.augment(input)
  #expect(result.interfaces.isEmpty)
  #expect(result.mountsByID["fixture"]?[0].options.contains("ro") == true)
  #expect(result.mountsByID["fixture"]?[1].options.contains("ro") == false)
  #expect(result.extensions.count == 1)

  var vz = VZVirtualMachineConfiguration()
  let allocator = Character.blockDeviceTagAllocator()
  try F02BalloonExtension().configureVZ(
    &vz,
    allocator: allocator,
    storageDeviceCount: 0,
    mountsByID: [:]
  )
  #expect(vz.memoryBalloonDevices.count == 1)
  #expect(vz.memoryBalloonDevices[0] is VZVirtioTraditionalMemoryBalloonDeviceConfiguration)
}
