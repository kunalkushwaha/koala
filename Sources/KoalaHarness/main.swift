import Foundation

private struct SelfTestResult: Encodable {
    let component = "koala-harness"
    let schemaVersion = 1
    let status = "ok"
}

private func writeJSON<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try HarnessOutput.encode(value))
}

private func usage() {
    let message = "Usage: koala-harness environment | self-test\n"
    FileHandle.standardError.write(Data(message.utf8))
}

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments {
    case ["environment"]:
        try writeJSON(EnvironmentReport.current())
    case ["self-test"]:
        let report = EnvironmentReport.current()
        guard report.operatingSystem.name == "macOS",
              report.virtualization.frameworkLoadable,
              report.virtualization.minimumCPUCount > 0,
              report.virtualization.maximumCPUCount >= report.virtualization.minimumCPUCount,
              report.virtualization.minimumMemoryBytes > 0,
              report.virtualization.maximumMemoryBytes >= report.virtualization.minimumMemoryBytes else {
            throw NSError(domain: "dev.koala.harness", code: 1)
        }
        try writeJSON(SelfTestResult())
    default:
        usage()
        exit(64)
    }
} catch {
    FileHandle.standardError.write(Data("koala-harness: \(error)\n".utf8))
    exit(1)
}
