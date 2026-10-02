import Foundation
import KoalaF02Core

private func value(after option: String, in arguments: [String]) throws -> String {
  guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
    throw F02Error.usage("missing required option \(option)")
  }
  return arguments[index + 1]
}

private func writeJSON<T: Encodable>(_ value: T) throws {
  FileHandle.standardOutput.write(try F02ArtifactPreparer.prettyJSON(value))
}

private func usage() {
  let text = """
    Usage:
      koala-f02 prepare --artifact-dir DIR --kernel FILE [--vminit REF] [--base REF]
      koala-f02 validate --artifact-dir DIR
      koala-f02 reset-writable --artifact-dir DIR
      koala-f02 run --artifact-dir DIR --evidence-dir DIR
      koala-f02 compatibility-check --artifact-dir DIR --major N
    """
  FileHandle.standardError.write(Data((text + "\n").utf8))
}

@main
struct KoalaF02Command {
  static func main() async {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      guard let command = args.first else {
        usage()
        throw F02Error.usage("missing command")
      }
      switch command {
      case "prepare":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        let kernel = URL(fileURLWithPath: try value(after: "--kernel", in: args))
        let vminit = (try? value(after: "--vminit", in: args)) ?? F02ArtifactPreparer.defaultVminit
        let base = (try? value(after: "--base", in: args)) ?? F02ArtifactPreparer.defaultBase
        let bundle = try await F02ArtifactPreparer.prepare(
          root: root,
          kernelSource: kernel,
          vminitReference: vminit,
          baseReference: base
        )
        try writeJSON(bundle.manifest)
      case "validate":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        let bundle = try F02ArtifactBundle.load(from: root)
        try writeJSON(try F02Compatibility.negotiate(manifest: bundle.manifest))
      case "reset-writable":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        try writeJSON(try F02ArtifactPreparer.resetWritable(root: root).manifest)
      case "run":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        let evidence = URL(fileURLWithPath: try value(after: "--evidence-dir", in: args))
        let bundle = try F02ArtifactBundle.load(from: root)
        try writeJSON(try await F02Runner.run(bundle: bundle, evidenceDirectory: evidence))
      case "compatibility-check":
        let root = URL(fileURLWithPath: try value(after: "--artifact-dir", in: args))
        let majorText = try value(after: "--major", in: args)
        guard let major = Int(majorText) else {
          throw F02Error.usage("--major must be an integer")
        }
        let bundle = try F02ArtifactBundle.load(from: root)
        try writeJSON(
          try F02Compatibility.negotiate(manifest: bundle.manifest, requestedMajor: major))
      default:
        usage()
        throw F02Error.usage("unknown command: \(command)")
      }
    } catch {
      FileHandle.standardError.write(Data("koala-f02: \(error)\n".utf8))
      exit(1)
    }
  }
}
