import Foundation
import Virtualization

struct OperatingSystemReport: Codable, Equatable {
    let name: String
    let version: String
    let architecture: String
}

struct VirtualizationReport: Codable, Equatable {
    let frameworkLoadable: Bool
    let minimumCPUCount: Int
    let maximumCPUCount: Int
    let minimumMemoryBytes: UInt64
    let maximumMemoryBytes: UInt64
}

struct EnvironmentReport: Codable, Equatable {
    let component: String
    let schemaVersion: Int
    let operatingSystem: OperatingSystemReport
    let virtualization: VirtualizationReport

    static func current() -> EnvironmentReport {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let versionString = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unsupported"
        #endif

        return EnvironmentReport(
            component: "koala-harness",
            schemaVersion: 1,
            operatingSystem: OperatingSystemReport(
                name: "macOS",
                version: versionString,
                architecture: architecture
            ),
            virtualization: VirtualizationReport(
                frameworkLoadable: true,
                minimumCPUCount: VZVirtualMachineConfiguration.minimumAllowedCPUCount,
                maximumCPUCount: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                minimumMemoryBytes: VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                maximumMemoryBytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize
            )
        )
    }
}

enum HarnessOutput {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data([0x0A])
    }
}
