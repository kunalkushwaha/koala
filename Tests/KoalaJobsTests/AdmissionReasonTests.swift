import Foundation
import KoalaCore
import KoalaResources
import Testing
@testable import KoalaJobs

// W18: a start refused for capacity says so, with figures `koala system
// info` shows, whichever check refused it.
@Test func capacityRefusalsAreAdmissionFailuresWithFigures() {
    let memory = StateStoreError.insufficientMemory(requested: 40_492_859_392, available: 39_755_291_034)
    #expect(VMLifecycleService.code(memory) == "RESOURCE_ADMISSION_FAILED")
    #expect(VMLifecycleService.admissionReason(memory) == "not enough memory for new VMs: this VM needs 37.7 GiB "
        + "(its memory plus host overhead) and 37.0 GiB is free for new VMs; see koala system info")
    let disk = StateStoreError.insufficientDisk(requested: 1 << 30, available: 300 << 20)
    #expect(VMLifecycleService.code(disk) == "RESOURCE_ADMISSION_FAILED")
    #expect(VMLifecycleService.admissionReason(disk) == "not enough disk space for new VMs: this VM needs 1.0 GiB "
        + "to grow into and 300 MiB is free for new VMs; see koala system info")
    let pressure = ResourceAdmissionError.pressure(.critical, cause: "free disk space is at or below Koala's reserve")
    #expect(VMLifecycleService.code(pressure) == "RESOURCE_ADMISSION_FAILED")
    #expect(VMLifecycleService.admissionReason(pressure)
        == "free disk space is at or below Koala's reserve; see koala system info")
    #expect(VMLifecycleService.admissionReason(StateStoreError.invalidState("Running")) == nil)
}
