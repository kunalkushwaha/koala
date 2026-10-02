import Foundation
import KoalaF02Core
import Testing

@testable import KoalaF05Core

@Test func admissionUsesAvailableSpaceWithoutFullLogicalReservation() {
  let ledger = F05Admission(
    availableBytes: 10 << 30,
    hostReserveBytes: 2 << 30,
    pendingPreparationBytes: 64 << 20,
    activeGrowthHeadroomBytes: 512 << 20
  )
  #expect(ledger.admits(initialAllocationBytes: 8 << 20, newGrowthHeadroomBytes: 1 << 30))
  #expect(!ledger.admits(initialAllocationBytes: 8 << 20, newGrowthHeadroomBytes: 8 << 30))
}

@Test func admissionFailsClosedOnOverflow() {
  let ledger = F05Admission(
    availableBytes: .max,
    hostReserveBytes: .max,
    pendingPreparationBytes: 1,
    activeGrowthHeadroomBytes: 0
  )
  #expect(!ledger.admits(initialAllocationBytes: 0, newGrowthHeadroomBytes: 0))
}

@Test func stagingIdentityIsOperationScoped() {
  let destination = URL(fileURLWithPath: "/tmp/disk.ext4")
  #expect(
    F05DiskFactory.stagingURL(for: destination, operationID: "abc").path
      == "/tmp/.disk.ext4.staging-abc"
  )
}

@Test func creationStrategiesHaveStableWireValues() {
  #expect(F05CreationStrategy.allCases.map(\.rawValue) == ["clone", "sparseCopy", "format"])
}

@Test func offlineUUIDMutationIsNarrowAndVerified() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let disk = root.appendingPathComponent("blank.ext4")
  try F02Filesystem.createBlank(at: disk, capacityBytes: 64 << 20, journaled: false)
  let before = try F02Filesystem.inspect(disk)
  let after = try F02Filesystem.assignUniqueIdentity(disk)
  #expect(before.uuid != after.uuid)
  #expect(after.journaled == false)
  #expect(after.metadataChecksummed == false)
  #expect(after.backupSuperblockGroups.isEmpty)
}

@Test func offlineUUIDMutationRejectsJournaledFilesystem() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let disk = root.appendingPathComponent("journaled.ext4")
  try F02Filesystem.createBlank(at: disk, capacityBytes: 64 << 20, journaled: true)
  #expect(throws: F02Error.self) {
    try F02Filesystem.assignUniqueIdentity(disk)
  }
}
