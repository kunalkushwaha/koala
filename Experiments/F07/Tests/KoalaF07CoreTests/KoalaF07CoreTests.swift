import Foundation
import Testing
@testable import KoalaF07Core

@Test func dedicatedWinsWhenItMeetsBudget() {
  let result = F07Selection.choose(
    dedicatedRunnable: true, dedicatedWithinBudget: true,
    sharedContainmentMatchesContract: true)
  #expect(result.0 == .dedicated)
  #expect(result.1 == false)
  #expect(result.2.contains("one VM"))
}

@Test func sharedRequiresBudgetFailureAndValidContainment() {
  let result = F07Selection.choose(
    dedicatedRunnable: true, dedicatedWithinBudget: false,
    sharedContainmentMatchesContract: true)
  #expect(result.0 == .shared)
  #expect(result.1 == false)
}

@Test func poolIsOnlyRequestedWhenNeitherExtremeQualifies() {
  let result = F07Selection.choose(
    dedicatedRunnable: false, dedicatedWithinBudget: false,
    sharedContainmentMatchesContract: false)
  #expect(result.0 == .dedicated)
  #expect(result.1 == true)
}

@Test func snapshotSeparatesHelperAndFrameworkAccounting() {
  let helper = F07ProcessMetric(
    pid: 10, role: "network-helper", path: "koala-net",
    physicalFootprintBytes: 100, residentBytes: 120,
    privateResidentBytes: 80, sharedResidentBytes: 40,
    userCPUTimeNanoseconds: 7, systemCPUTimeNanoseconds: 3)
  let framework = F07ProcessMetric(
    pid: 20, role: "apple-virtualization-framework", path: "Virtualization",
    physicalFootprintBytes: 200, residentBytes: 250,
    privateResidentBytes: 150, sharedResidentBytes: 100,
    userCPUTimeNanoseconds: 4, systemCPUTimeNanoseconds: 6)
  let snapshot = F07Snapshot(phase: "active", processes: [framework, helper])
  #expect(snapshot.helperCount == 1)
  #expect(snapshot.frameworkProcessCount == 1)
  #expect(snapshot.helperPhysicalFootprintBytes == 100)
  #expect(snapshot.frameworkPhysicalFootprintBytes == 200)
  #expect(snapshot.helperCPUTimeNanoseconds == 10)
  #expect(snapshot.sharedBytesAggregation.contains("not summed"))
}
