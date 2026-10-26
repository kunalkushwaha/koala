import Foundation
import KoalaRelease

/// koala-runtime: the maintainer's release tool (R01B). Not installed for users.
/// L05A: on Linux the signing key is an owner-only file (ReleaseKeyFiles), in
/// the default key directory or another one.
#if canImport(Security)
let keyFlag = "--keychain", keyOption = "[--keychain PATH]"
#else
let keyFlag = "--key-directory", keyOption = "[--key-directory DIR]"
#endif

let usage = """
usage:
  koala-runtime key create --key-id ID \(keyOption)
  koala-runtime key public --key-id ID \(keyOption)
  koala-runtime bundle --runtime-build DIR --version V --key-id ID --output DIR
                       [--profiles lean|lean,full] [--lean-control FILE] \(keyOption) [--repo DIR]
  koala-runtime verify --release DIR --trust FILE
  koala-runtime import --release DIR --trust FILE --artifact-root DIR --state-root DIR
  koala-runtime publish --release DIR --trust FILE --repository REGISTRY/REPO --tag TAG
                        [--username USER --password-stdin] [--pin-leaf-sha256 HEX]
  koala-runtime pull --reference REGISTRY/REPO@sha256:DIGEST --trust FILE --output DIR
                     [--pin-leaf-sha256 HEX]
  koala-runtime sign --key-id ID --input FILE --output FILE \(keyOption)
"""

func options(_ arguments: ArraySlice<String>, allowed: Set<String>) throws -> [String: String] {
    var values: [String: String] = [:]
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        if flag == "--password-stdin", allowed.contains(flag), values[flag] == nil { values[flag] = "yes"; continue }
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

/// "registry/owner/name" -> ("registry", "owner/name").
func split(_ value: String) throws -> (String, String) {
    guard let slash = value.firstIndex(of: "/"), !value[..<slash].isEmpty, value.index(after: slash) < value.endIndex else {
        throw ReleaseError.invalid("expected REGISTRY/REPOSITORY, got \(value)")
    }
    return (String(value[..<slash]), String(value[value.index(after: slash)...]))
}

func printJSON(_ object: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
}

func run() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch (arguments.first, arguments.dropFirst().first) {
    case ("key", "create"):
        let values = try options(arguments.dropFirst(2), allowed: ["--key-id", keyFlag])
        let keyID = try required(values, "--key-id")
        let publicKey = try ReleaseKeyStore(path: values[keyFlag]).create(keyID: keyID)
        try printJSON([keyID: publicKey.rawRepresentation.base64EncodedString()])
    case ("key", "public"):
        let values = try options(arguments.dropFirst(2), allowed: ["--key-id", keyFlag])
        let keyID = try required(values, "--key-id")
        let key = try ReleaseKeyStore(path: values[keyFlag]).signingKey(keyID: keyID)
        try printJSON([keyID: key.publicKey.rawRepresentation.base64EncodedString()])
    case ("bundle", _):
        let values = try options(arguments.dropFirst(), allowed: [
            "--runtime-build", "--version", "--key-id", "--output", keyFlag, "--repo", "--profiles",
            "--lean-control"])
        let profiles = values["--profiles"] ?? "lean,full"
        guard ["lean", "lean,full"].contains(profiles) else { throw ReleaseError.invalid("--profiles is lean or lean,full") }
        let keyID = try required(values, "--key-id")
        let repo = URL(fileURLWithPath: values["--repo"] ?? FileManager.default.currentDirectoryPath)
        let transcripts = repo.appendingPathComponent("docs/contracts/fixtures/guest")
        let key = try ReleaseKeyStore(path: values[keyFlag]).signingKey(keyID: keyID)
        let index = try ReleaseBuilder.build(ReleaseInputs(
            runtimeBuild: URL(fileURLWithPath: try required(values, "--runtime-build")),
            version: try required(values, "--version"), keyID: keyID,
            output: URL(fileURLWithPath: try required(values, "--output")),
            leanTranscript: transcripts.appendingPathComponent("lean/transcript.jsonl"),
            fullTranscript: transcripts.appendingPathComponent("full/transcript.jsonl"),
            includeFull: profiles == "lean,full",
            leanControl: values["--lean-control"].map { URL(fileURLWithPath: $0) }), key: key)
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
            "full": verified.fullDigest.map { $0 as Any } ?? NSNull(), "catalog": verified.catalogDigest.map { $0 as Any } ?? NSNull(),
            "files": verified.index.files.count,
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
    case ("publish", _):
        let values = try options(arguments.dropFirst(), allowed: [
            "--release", "--trust", "--repository", "--tag", "--username", "--password-stdin", "--pin-leaf-sha256"])
        let (registry, repository) = try split(try required(values, "--repository"))
        var credential: ReleaseRegistryClient.Credential?
        if let username = values["--username"] {
            guard values["--password-stdin"] == "yes" else { throw ReleaseError.invalid("--username needs --password-stdin") }
            var password = FileHandle.standardInput.readDataToEndOfFile()
            while password.last == 10 || password.last == 13 { password.removeLast() }
            guard !password.isEmpty else { throw ReleaseError.invalid("empty password on stdin") }
            credential = .init(username: username, password: password)
        }
        let release = URL(fileURLWithPath: try required(values, "--release"))
        let published = try await ReleaseOCI.publish(
            release: release, trust: try ReleaseTrust.load(URL(fileURLWithPath: try required(values, "--trust"))),
            client: ReleaseRegistryClient(registry: registry, repository: repository, credential: credential,
                                          pinnedLeafSHA256: values["--pin-leaf-sha256"]),
            tag: try required(values, "--tag"),
            scratch: FileManager.default.temporaryDirectory.appendingPathComponent("koala-publish-\(UUID().uuidString)"))
        try printJSON(["reference": published.reference, "uploadedBlobs": published.uploaded,
                       "reusedBlobs": published.reused, "largestBlobBytes": published.largestBlob])
    case ("pull", _):
        let values = try options(arguments.dropFirst(), allowed: ["--reference", "--trust", "--output", "--pin-leaf-sha256"])
        let reference = try required(values, "--reference")
        guard let at = reference.firstIndex(of: "@") else { throw ReleaseError.invalid("--reference needs @sha256:DIGEST") }
        let (registry, repository) = try split(String(reference[..<at]))
        let pulled = try await ReleaseOCI.pull(
            digest: String(reference[reference.index(after: at)...]),
            client: ReleaseRegistryClient(registry: registry, repository: repository,
                                          pinnedLeafSHA256: values["--pin-leaf-sha256"]),
            trust: try ReleaseTrust.load(URL(fileURLWithPath: try required(values, "--trust"))),
            output: URL(fileURLWithPath: try required(values, "--output")))
        try printJSON(["downloadedFiles": pulled.downloadedFiles, "keptFiles": pulled.keptFiles,
                       "lean": pulled.verified.leanDigest, "version": pulled.verified.index.version])
    case ("sign", _):
        // W15: the template index's signature, in the release envelope.
        let values = try options(arguments.dropFirst(), allowed: ["--key-id", "--input", "--output", keyFlag])
        let keyID = try required(values, "--key-id")
        let output = try required(values, "--output")
        let digest = try DetachedSignature.sign(
            input: URL(fileURLWithPath: try required(values, "--input")), output: URL(fileURLWithPath: output),
            key: try ReleaseKeyStore(path: values[keyFlag]).signingKey(keyID: keyID), keyID: keyID)
        try printJSON(["keyId": keyID, "payloadSHA256": digest, "signature": output])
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
