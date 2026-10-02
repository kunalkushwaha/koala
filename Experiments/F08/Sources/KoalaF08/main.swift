import Foundation
import KoalaF08Core

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F08Error.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func writeJSON<T: Encodable>(_ value: T) throws {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  encoder.dateEncodingStrategy = .iso8601
  var data = try encoder.encode(value)
  data.append(0x0a)
  FileHandle.standardOutput.write(data)
}

private func usage() {
  let text = """
    Usage:
      koala-f08 extract-agent --init-block FILE --output-dir DIR
      koala-f08 prepare --artifact-dir DIR --rootfs-tar FILE --kernel FILE --agent-dir DIR
      koala-f08 validate --artifact-dir DIR [--verify-large-disks]
      koala-f08 profile-check --artifact-dir DIR --profile NAME --platform NAME --catalog NAME
      koala-f08 run --artifact-dir DIR --f02-artifact-dir DIR --helper FILE --evidence-dir DIR
    """
  FileHandle.standardError.write(Data((text + "\n").utf8))
}

@main
struct KoalaF08Command {
  static func main() async {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      guard let command = args.first else { throw F08Error.usage("missing command") }
      switch command {
      case "extract-agent":
        try F08ArtifactBuilder.extractAgent(
          initBlock: URL(fileURLWithPath: try value(after: "--init-block", in: args)),
          output: URL(fileURLWithPath: try value(after: "--output-dir", in: args)))
      case "prepare":
        let bundle = try await F08ArtifactBuilder.prepare(
          root: URL(fileURLWithPath: try value(after: "--artifact-dir", in: args)),
          rootTar: URL(fileURLWithPath: try value(after: "--rootfs-tar", in: args)),
          kernelSource: URL(fileURLWithPath: try value(after: "--kernel", in: args)),
          agentDirectory: URL(fileURLWithPath: try value(after: "--agent-dir", in: args)))
        try writeJSON(bundle.manifest)
      case "validate":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        let bundle = try F08ArtifactBundle.load(
          from: root, verifyLargeDisks: args.contains("--verify-large-disks"))
        try writeJSON(bundle.manifest)
      case "profile-check":
        let bundle = try F08ArtifactBundle.load(
          from: URL(fileURLWithPath: try value(after: "--artifact-dir", in: args)))
        try F08Compatibility.validate(
          manifest: bundle.manifest,
          requestedProfile: try value(after: "--profile", in: args),
          requestedPlatform: try value(after: "--platform", in: args),
          requestedCatalogID: try value(after: "--catalog", in: args))
        try writeJSON(["status": "compatible"])
      case "run":
        let report = try await F08Runner.run(
          artifacts: URL(fileURLWithPath: try value(after: "--artifact-dir", in: args)),
          f02Artifacts: URL(fileURLWithPath: try value(after: "--f02-artifact-dir", in: args)),
          helper: URL(fileURLWithPath: try value(after: "--helper", in: args)),
          evidence: URL(fileURLWithPath: try value(after: "--evidence-dir", in: args)))
        try writeJSON(report)
      default:
        usage()
        throw F08Error.usage("unknown command: \(command)")
      }
    } catch {
      usage()
      FileHandle.standardError.write(Data("koala-f08: \(error)\n".utf8))
      exit(1)
    }
  }
}
