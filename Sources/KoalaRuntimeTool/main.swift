import Foundation
import KoalaRelease

/// koala-runtime: the maintainer's release tool (R01B). Not installed for users.
let usage = """
usage:
  koala-runtime key create --key-id ID [--keychain PATH]
  koala-runtime key public --key-id ID [--keychain PATH]
  koala-runtime bundle --runtime-build DIR --version V --key-id ID --output DIR
                       [--keychain PATH] [--repo DIR]
  koala-runtime verify --release DIR --trust FILE
  koala-runtime import --release DIR --trust FILE --artifact-root DIR --state-root DIR
"""

func options(_ arguments: ArraySlice<String>, allowed: Set<String>) throws -> [String: String] {
    var values: [String: String] = [:]
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        guard allowed.contains(flag), values[flag] == nil, let value = iterator.next() else {
            throw ReleaseError.invalid("unexpected argument \(flag)\n\(usage)")
        }
        values[flag] = value
    }
    return values
}

func required(_ values: [String: String], _ flag: String) throws -> String {
    guard let value = values[flag] else { throw ReleaseError.invalid("missing \(flag)\n\(usage)") }
    return value
}

func printJSON(_ object: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
}

func run() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch (arguments.first, arguments.dropFirst().first) {
    case ("key", "create"):
        let values = try options(arguments.dropFirst(2), allowed: ["--key-id", "--keychain"])
        let keyID = try required(values, "--key-id")
        let publicKey = try ReleaseKeychain(path: values["--keychain"]).create(keyID: keyID)
        try printJSON([keyID: publicKey.rawRepresentation.base64EncodedString()])
    case ("key", "public"):
        let values = try options(arguments.dropFirst(2), allowed: ["--key-id", "--keychain"])
        let keyID = try required(values, "--key-id")
        let key = try ReleaseKeychain(path: values["--keychain"]).signingKey(keyID: keyID)
        try printJSON([keyID: key.publicKey.rawRepresentation.base64EncodedString()])
    case ("bundle", _):
        let values = try options(arguments.dropFirst(), allowed: [
            "--runtime-build", "--version", "--key-id", "--output", "--keychain", "--repo"])
        let keyID = try required(values, "--key-id")
        let repo = URL(fileURLWithPath: values["--repo"] ?? FileManager.default.currentDirectoryPath)
        let transcripts = repo.appendingPathComponent("docs/contracts/fixtures/guest")
        let key = try ReleaseKeychain(path: values["--keychain"]).signingKey(keyID: keyID)
        let index = try ReleaseBuilder.build(ReleaseInputs(
            runtimeBuild: URL(fileURLWithPath: try required(values, "--runtime-build")),
            version: try required(values, "--version"), keyID: keyID,
            output: URL(fileURLWithPath: try required(values, "--output")),
            leanTranscript: transcripts.appendingPathComponent("lean/transcript.jsonl"),
            fullTranscript: transcripts.appendingPathComponent("full/transcript.jsonl")), key: key)
        try printJSON([
            "version": index.version, "keyId": index.keyId,
            "runtimes": index.runtimes.mapValues { ["digest": $0.digest, "family": $0.family] },
            "catalogs": index.catalogs, "files": index.files.count,
        ])
    case ("verify", _):
        let values = try options(arguments.dropFirst(), allowed: ["--release", "--trust"])
        let verified = try ReleaseVerifier.verify(
            URL(fileURLWithPath: try required(values, "--release")),
            trust: try ReleaseTrust.load(URL(fileURLWithPath: try required(values, "--trust"))))
        try printJSON([
            "verified": true, "version": verified.index.version, "lean": verified.leanDigest,
            "full": verified.fullDigest, "catalog": verified.catalogDigest, "files": verified.index.files.count,
        ])
    case ("import", _):
        let values = try options(arguments.dropFirst(), allowed: [
            "--release", "--trust", "--artifact-root", "--state-root"])
        let result = try await ReleaseImporter.importRelease(
            URL(fileURLWithPath: try required(values, "--release")),
            trust: try ReleaseTrust.load(URL(fileURLWithPath: try required(values, "--trust"))),
            artifactRoot: URL(fileURLWithPath: try required(values, "--artifact-root")),
            stateRoot: URL(fileURLWithPath: try required(values, "--state-root")))
        try printJSON([
            "configuration": result.configuration, "imported": result.imported,
            "alreadyPresent": result.alreadyPresent,
        ])
    default:
        throw ReleaseError.invalid(usage)
    }
}

do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("koala-runtime: \(error)\n".utf8))
    exit(1)
}
