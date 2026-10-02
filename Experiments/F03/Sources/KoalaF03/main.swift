import Foundation
import KoalaF03Core

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F03Error.invalid("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func runDirectory(_ arguments: [String]) throws -> URL {
  URL(fileURLWithPath: try value(after: "--run-dir", in: arguments))
}

private func writeJSON<T: Encodable>(_ value: T) throws {
  var data = try F03Files.encoder.encode(value)
  data.append(0x0a)
  try FileHandle.standardOutput.write(contentsOf: data)
}

private func usage() {
  let message = """
    Usage:
      koala-f03 authorize --run-dir DIR --artifact-dir DIR
      koala-f03 manager --run-dir DIR --executable FILE
      koala-f03 worker --run-dir DIR --artifact-dir DIR --run-id UUID --executable FILE
      koala-f03 helper --run-dir DIR
      koala-f03 status --run-dir DIR
      koala-f03 stop --run-dir DIR
      koala-f03 lease-check --run-dir DIR
    """
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

@main
struct KoalaF03Command {
  static func main() async {
    do {
      let arguments = Array(CommandLine.arguments.dropFirst())
      guard let command = arguments.first else {
        usage()
        throw F03Error.invalid("missing command")
      }
      switch command {
      case "authorize":
        let authorization = try F03Lifecycle.authorize(
          runDirectory: try runDirectory(arguments),
          artifactDirectory: URL(
            fileURLWithPath: try value(after: "--artifact-dir", in: arguments))
        )
        try writeJSON(authorization)
      case "manager":
        try await F03Lifecycle.runManager(
          runDirectory: try runDirectory(arguments),
          executable: URL(fileURLWithPath: try value(after: "--executable", in: arguments))
        )
      case "worker":
        guard let runID = UUID(uuidString: try value(after: "--run-id", in: arguments)) else {
          throw F03Error.invalid("--run-id is not a UUID")
        }
        try await F03Lifecycle.runWorker(
          runDirectory: try runDirectory(arguments),
          artifactDirectory: URL(
            fileURLWithPath: try value(after: "--artifact-dir", in: arguments)),
          runID: runID,
          executable: URL(fileURLWithPath: try value(after: "--executable", in: arguments))
        )
      case "helper":
        try F03Lifecycle.runHelper(runDirectory: try runDirectory(arguments))
      case "status":
        try writeJSON(try F03Lifecycle.status(runDirectory: try runDirectory(arguments)))
      case "stop":
        try writeJSON(try F03Lifecycle.stop(runDirectory: try runDirectory(arguments)))
      case "lease-check":
        try writeJSON(try F03Lifecycle.leaseObservation(runDirectory: try runDirectory(arguments)))
      default:
        usage()
        throw F03Error.invalid("unknown command: \(command)")
      }
    } catch {
      FileHandle.standardError.write(Data("koala-f03: \(error)\n".utf8))
      exit(1)
    }
  }
}
