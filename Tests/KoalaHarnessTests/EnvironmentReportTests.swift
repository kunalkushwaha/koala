import Foundation
import Testing
@testable import KoalaHarness

@Test func environmentReportEncodesStableFields() throws {
    let report = EnvironmentReport(
        component: "koala-harness",
        schemaVersion: 1,
        operatingSystem: OperatingSystemReport(name: "macOS", version: "26.4.1", architecture: "arm64"),
        virtualization: VirtualizationReport(
            frameworkLoadable: true,
            minimumCPUCount: 1,
            maximumCPUCount: 8,
            minimumMemoryBytes: 1_073_741_824,
            maximumMemoryBytes: 17_179_869_184
        )
    )

    let data = try HarnessOutput.encode(report)
    let decoded = try JSONDecoder().decode(EnvironmentReport.self, from: data)

    #expect(decoded == report)
    #expect(data.last == 0x0A)
}
