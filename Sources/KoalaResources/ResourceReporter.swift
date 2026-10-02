import Foundation
import KoalaCore

public enum ResourceReporter {
    public static func report(
        sample: HostResourceSample, budget: ResourceBudget,
        reservations: ResourceReservationSnapshot,
        configuredGuestMemoryBytes: Int64,
        guestReportedMemoryBytes: Int64? = nil,
        worker: ProcessResourceMetrics? = nil,
        helper: ProcessResourceMetrics? = nil,
        virtualizationProcess: ProcessResourceMetrics? = nil,
        files: [FileResourceMetrics] = []
    ) throws -> ResourceReport {
        let now = sample.sampledAt
        func metric(
            _ value: Int64, _ provenance: MetricProvenance, _ source: String
        ) -> ResourceMetric {
            ResourceMetric(
                value: value, unit: "bytes", provenance: provenance,
                sampledAt: now, source: source)
        }
        let guest = guestReportedMemoryBytes.map {
            metric($0, .guestReportedUntrusted, "guest-agent")
        }
        return ResourceReport(
            hostPhysicalMemory: metric(
                sample.physicalMemoryBytes, .hostObserved, "sysctl.hw.memsize"),
            hostAvailableMemory: metric(
                sample.availableMemoryBytes, .hostObserved,
                "host_statistics64:free+inactive+speculative+purgeable"),
            hostMemoryReserve: metric(
                try budget.memoryReserve(physicalBytes: sample.physicalMemoryBytes),
                .derivedReservation, "resource-budget"),
            configuredGuestMemory: metric(
                configuredGuestMemoryBytes, .configured, "vm-spec"),
            reservedHostOverhead: metric(
                reservations.hostOverheadBytes, .derivedReservation, "state.sqlite3"),
            guestReportedMemory: guest,
            worker: worker, helper: helper, virtualizationProcess: virtualizationProcess,
            filesystemCapacity: metric(
                sample.filesystemCapacityBytes, .hostObserved, "statfs.capacity"),
            filesystemAvailable: metric(
                sample.filesystemAvailableBytes, .hostObserved, "statfs.available"),
            filesystemReserve: metric(
                try budget.diskReserve(capacityBytes: sample.filesystemCapacityBytes),
                .derivedReservation, "resource-budget"),
            preparationReservations: metric(
                reservations.preparationBytes, .derivedReservation, "state.sqlite3"),
            growthReservations: metric(
                reservations.diskGrowthBytes, .derivedReservation, "state.sqlite3"),
            files: files)
    }
}
