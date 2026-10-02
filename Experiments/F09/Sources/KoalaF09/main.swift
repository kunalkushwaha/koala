import Foundation
import KoalaF09Core

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F09Error.invalid("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func intValue(after option: String, in arguments: [String]) throws -> Int32 {
  guard let value = Int32(try value(after: option, in: arguments)) else {
    throw F09Error.invalid("\(option) is not an integer")
  }
  return value
}

private func writeStandardOutput<T: Encodable>(_ value: T) throws {
  try F09JSON.write(value, to: STDOUT_FILENO)
}

@main
struct KoalaF09Command {
  static func main() async {
    do {
      let arguments = Array(CommandLine.arguments.dropFirst())
      guard let command = arguments.first else { throw F09Error.invalid("missing command") }
      switch command {
      case "probe":
        let forbidden = arguments.enumerated().compactMap { index, argument in
          argument == "--forbidden" && arguments.indices.contains(index + 1)
            ? arguments[index + 1] : nil
        }
        let report = F09Authority.makeRoleReport(
          role: try value(after: "--role", in: arguments),
          allowedDescriptor: arguments.contains("--allowed-fd")
            ? try intValue(after: "--allowed-fd", in: arguments) : nil,
          allowedMarker: arguments.contains("--allowed-marker")
            ? try value(after: "--allowed-marker", in: arguments) : nil,
          forbiddenPaths: forbidden,
          loopbackPort: UInt16(try intValue(after: "--loopback-port", in: arguments)),
          networkExpected: try value(after: "--network", in: arguments) == "allowed",
          keychainPath: try value(after: "--keychain", in: arguments),
          keychainService: try value(after: "--keychain-service", in: arguments),
          keychainAccount: try value(after: "--keychain-account", in: arguments))
        try writeStandardOutput(report)
      case "extract-plan":
        let input = try intValue(after: "--input-fd", in: arguments)
        try writeStandardOutput(try F09Extractor.plan(inputDescriptor: input))
      case "extract-write":
        let input = try intValue(after: "--input-fd", in: arguments)
        let mappings: [String: Int32] = try Dictionary(
          uniqueKeysWithValues: arguments.enumerated().compactMap { index, argument in
            guard argument == "--output", arguments.indices.contains(index + 1) else {
              return nil
            }
            let value = arguments[index + 1].split(separator: "=", maxSplits: 1).map(String.init)
            guard value.count == 2, let descriptor = Int32(value[1]) else {
              throw F09Error.invalid("invalid --output mapping")
            }
            return (value[0], descriptor)
          })
        let written = try F09Extractor.extractToFiles(
          inputDescriptor: input, outputs: mappings)
        let report = F09Authority.makeRoleReport(
          role: "koala-image",
          allowedDescriptor: nil,
          allowedMarker: nil,
          forbiddenPaths: arguments.enumerated().compactMap { index, argument in
            argument == "--forbidden" && arguments.indices.contains(index + 1)
              ? arguments[index + 1] : nil
          },
          loopbackPort: UInt16(try intValue(after: "--loopback-port", in: arguments)),
          networkExpected: false,
          keychainPath: try value(after: "--keychain", in: arguments),
          keychainService: try value(after: "--keychain-service", in: arguments),
          keychainAccount: try value(after: "--keychain-account", in: arguments))
        try writeStandardOutput(F09ExtractionReport(written: written, role: report))
      case "worker":
        let report = try await F09Worker.run(
          forbiddenPaths: arguments.enumerated().compactMap { index, argument in
            argument == "--forbidden" && arguments.indices.contains(index + 1)
              ? arguments[index + 1] : nil
          },
          loopbackPort: UInt16(try intValue(after: "--loopback-port", in: arguments)),
          keychainPath: try value(after: "--keychain", in: arguments),
          keychainService: try value(after: "--keychain-service", in: arguments),
          keychainAccount: try value(after: "--keychain-account", in: arguments),
          kernelPath: try value(after: "--kernel", in: arguments),
          initialFilesystemPath: try value(after: "--init", in: arguments),
          baseFilesystemPath: try value(after: "--base", in: arguments),
          writableDiskPath: try value(after: "--writable", in: arguments),
          bootLogPath: try value(after: "--boot-log", in: arguments),
          readOnlyShare: try value(after: "--share-ro", in: arguments),
          writableShare: try value(after: "--share-rw", in: arguments))
        try writeStandardOutput(report)
      case "run":
        let evidence = URL(
          fileURLWithPath: try value(after: "--evidence-dir", in: arguments))
        let report = try await F09Runner.run(
          artifactDirectory: URL(
            fileURLWithPath: try value(after: "--artifact-dir", in: arguments)),
          evidenceDirectory: evidence,
          workerExecutable: URL(
            fileURLWithPath: try value(after: "--worker", in: arguments)),
          networkProbeExecutable: URL(
            fileURLWithPath: try value(after: "--network-probe", in: arguments)),
          extractorExecutable: URL(
            fileURLWithPath: try value(after: "--extractor", in: arguments)),
          networkHelperExecutable: URL(
            fileURLWithPath: try value(after: "--network-helper", in: arguments)),
          keychainPath: try value(after: "--keychain", in: arguments),
          keychainService: try value(after: "--keychain-service", in: arguments),
          keychainAccount: try value(after: "--keychain-account", in: arguments))
        let data = try F09JSON.encoder.encode(report)
        try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
        try writeStandardOutput(report)
      default:
        throw F09Error.invalid("unknown command \(command)")
      }
    } catch {
      FileHandle.standardError.write(Data("koala-f09: \(error)\n".utf8))
      exit(1)
    }
  }
}
