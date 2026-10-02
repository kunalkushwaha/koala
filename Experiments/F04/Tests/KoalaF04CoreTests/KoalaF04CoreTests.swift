import Foundation
import Testing

@testable import KoalaF04Core

@Test func admissionNeverCreditsBalloonOrGuestClaims() {
  var ledger = F04AdmissionLedger(
    configuredRAMBytes: 512 << 20,
    overheadAllowanceBytes: 64 << 20
  )
  let expected = ledger.reservedBytes
  let events: [F04AdmissionEvent] = [
    .balloonRequested(256 << 20),
    .guestAcknowledged(128 << 20),
    .guestResponseMissing,
    .guestUnresponsive,
  ]
  for event in events {
    ledger.record(event)
    #expect(ledger.reservedBytes == expected)
  }
  #expect(ledger.guestResponsive == false)
}

@Test func processAttributionDeduplicatesPIDs() {
  let item = F04ProcessMemory(
    pid: 42,
    role: "worker",
    path: "/tmp/worker",
    physFootprintBytes: 100,
    residentBytes: 120,
    privateResidentBytes: 80,
    sharedResidentBytes: 40
  )
  let sample = F04Sample(
    phase: "test",
    timestamp: .now,
    balloonTargetBytes: 1,
    guest: nil,
    host: F04HostMemory(
      pageSize: 16_384,
      freeBytes: 1,
      activeBytes: 2,
      inactiveBytes: 3,
      wiredBytes: 4,
      compressedBytes: 5
    ),
    processes: [item, item]
  )
  #expect(sample.processes.count == 1)
  #expect(sample.attributedPhysFootprintBytes == 100)
  #expect(sample.sharedBytesAggregation.contains("not summed"))
}

@Test func capabilityHasStableWireValues() throws {
  let encoded = try JSONEncoder().encode(F04Capability.unsupported)
  #expect(String(decoding: encoded, as: UTF8.self) == "\"unsupported\"")
}
