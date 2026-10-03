import Darwin
import Foundation
import KoalaConfiguration

private struct ErrorOutput: Codable {
    let code: String
    let pointer: String
    let message: String
}

private func write<T: Encodable>(_ value: T, to handle: FileHandle) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    try handle.write(contentsOf: encoder.encode(value) + Data([0x0a]))
}

private func validatedVM(at path: String) throws -> VMConfigurationFile {
    let result = try ConfigurationFileLoader.load(at: URL(fileURLWithPath: path))
    guard case .virtualMachine(let file) = result.document else {
        throw ConfigurationError(
            code: "INVALID_CONFIGURATION", pointer: "/kind",
            message: "A virtual-machine configuration is required.")
    }
    return file
}

@main struct Main {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "validate" where arguments.count == 2:
                let result = try ConfigurationFileLoader.load(
                    at: URL(fileURLWithPath: arguments[1]))
                try FileHandle.standardOutput.write(contentsOf: result.canonicalData)
            case "daemon" where arguments.count == 2:
                let result = try ConfigurationFileLoader.loadDaemonConfiguration(
                    at: URL(fileURLWithPath: arguments[1]))
                try FileHandle.standardOutput.write(contentsOf: result.canonicalData)
            case "export" where arguments.count == 8:
                guard let profile = VMConfigurationProfile(rawValue: arguments[2]),
                      let vcpus = Int(arguments[3]),
                      let memoryMiB = Int(arguments[4]),
                      let diskMiB = Int(arguments[5]) else {
                    throw ConfigurationError(
                        code: "INVALID_ARGUMENT", pointer: "",
                        message: "Export profile and resources are invalid.")
                }
                let output = try PortableVMExport.encode(
                    validatedVM(at: arguments[1]),
                    resolvedProfile: profile,
                    resolvedResources: VMResources(
                        vcpus: vcpus, memoryMiB: memoryMiB, diskMiB: diskMiB),
                    resolvedImageDigest: arguments[6],
                    runtimeBundleDigest: arguments[7])
                try FileHandle.standardOutput.write(contentsOf: output)
            default:
                throw ConfigurationError(
                    code: "INVALID_ARGUMENT", pointer: "", message:
                    "usage: validate FILE | daemon FILE | export FILE PROFILE VCPUS MEMORY_MIB DISK_MIB IMAGE_DIGEST RUNTIME_DIGEST")
            }
        } catch let error as ConfigurationError {
            try? write(
                ErrorOutput(code: error.code, pointer: error.pointer, message: error.message),
                to: .standardError)
            exit(2)
        } catch {
            try? write(
                ErrorOutput(code: "INTERNAL", pointer: "", message: String(describing: error)),
                to: .standardError)
            exit(1)
        }
    }
}
