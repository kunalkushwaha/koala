import Foundation
import CryptoKit
import KoalaConfiguration
import KoalaCore
@testable import KoalaExecution
import KoalaImage
import Testing

private func process(_ json: String) throws -> VMProcess {
    try JSONDecoder().decode(VMProcess.self, from: Data(json.utf8))
}

@Test func primaryResolutionHonorsOmissionEmptyMergeAndNamedUser() throws {
    let users = try GuestPasswdDatabase(data: Data(
        "root:x:0:0:root:/root:/bin/sh\nbuilder:x:1001:1002::/work:/bin/sh\n".utf8))
    let image = OCIProcessConfiguration(
        entrypoint: ["/bin/tool"], arguments: ["serve"],
        environment: ["A=image", "B=first", "B=last"],
        workingDirectory: "/image", user: "builder")
    let resolved = try ProcessResolver.primary(
        image: image,
        overrides: process("""
        {"environment":{"A":"override","EMPTY":""},"terminal":true}
        """), users: users)
    #expect(resolved.argv == ["/bin/tool", "serve"])
    #expect(resolved.environment == ["A": "override", "B": "last", "EMPTY": ""])
    #expect(resolved.cwd == "/image")
    #expect(resolved.user == "1001:1002")
    #expect(resolved.terminal)

    #expect(throws: ProcessResolutionError.emptyCommand) {
        try ProcessResolver.primary(
            image: image,
            overrides: process("{\"entrypoint\":[],\"arguments\":[]}"),
            users: users)
    }
}

@Test func additionalExecUsesExplicitArgvWithoutShellOrImageCommand() throws {
    let hostile = "$(touch /tmp/koala-must-not-exist); echo `id`"
    let resolved = try ProcessResolver.additional(
        image: OCIProcessConfiguration(
            entrypoint: ["/ignored"], arguments: ["ignored"],
            environment: ["PATH=/bin", "VALUE=image"],
            workingDirectory: "/src", user: "42:43"),
        request: AdditionalExecutionInput(
            runID: "run", arguments: ["/bin/printf", hostile],
            environment: ["VALUE": "request"]))
    #expect(resolved.argv == ["/bin/printf", hostile])
    #expect(resolved.environment == ["PATH": "/bin", "VALUE": "request"])
    #expect(resolved.cwd == "/src")
    #expect(resolved.user == "42:43")
}

@Test func resolverRejectsMalformedBoundariesBeforeDispatch() throws {
    #expect(throws: ProcessResolutionError.invalidWorkingDirectory) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(),
            request: AdditionalExecutionInput(
                runID: "run", arguments: ["true"], workingDirectory: "relative"))
    }
    #expect(throws: ProcessResolutionError.invalidEnvironment) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(),
            request: AdditionalExecutionInput(
                runID: "run", arguments: ["true"], environment: ["BAD=KEY": "x"]))
    }
    #expect(throws: ProcessResolutionError.namedUserUnavailable) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(user: "nobody"),
            request: AdditionalExecutionInput(runID: "run", arguments: ["true"]))
    }
    #expect(throws: ProcessResolutionError.deadlineUnavailable) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(),
            request: AdditionalExecutionInput(
                runID: "run", arguments: ["true"], timeoutSeconds: 1))
    }
    #expect(throws: ProcessResolutionError.tooManyArguments) {
        try ProcessResolver.primary(
            image: OCIProcessConfiguration(
                entrypoint: Array(repeating: "e", count: 64),
                arguments: Array(repeating: "a", count: 193)),
            overrides: process("{}"))
    }
    #expect(throws: ProcessResolutionError.invalidArgument) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(),
            request: AdditionalExecutionInput(
                runID: "run", arguments: Array(
                    repeating: String(repeating: "a", count: 4096), count: 17)))
    }
    #expect(throws: ProcessResolutionError.invalidEnvironment) {
        try ProcessResolver.additional(
            image: OCIProcessConfiguration(),
            request: AdditionalExecutionInput(
                runID: "run", arguments: ["true"],
                environment: Dictionary(uniqueKeysWithValues: (0..<17).map {
                    ("K\($0)", String(repeating: "v", count: 16_384))
                })))
    }
}

@Test func contentStoreProviderReadsVerifiedOCIProcessMetadata() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w01b-oci-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("content"), state: state)
    func descriptor(_ data: Data, media: String) -> OCIDescriptor {
        OCIDescriptor(
            mediaType: media,
            digest: "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            size: Int64(data.count))
    }
    let configData = Data("""
    {"architecture":"arm64","os":"linux","config":{"Entrypoint":["/bin/app"],
    "Cmd":["serve"],"Env":["A=1"],"WorkingDir":"/srv","User":"1000:1000"}}
    """.utf8)
    let manifestData = Data("{\"schemaVersion\":2}".utf8)
    let layerData = Data("layer".utf8)
    let config = descriptor(configData, media: OCIMediaType.config)
    let manifest = descriptor(manifestData, media: OCIMediaType.manifest)
    let layer = descriptor(layerData, media: "application/vnd.oci.image.layer.v1.tar")
    for (item, data, kind) in [
        (config, configData, "oci-config"),
        (manifest, manifestData, "oci-manifest"),
        (layer, layerData, "oci-layer"),
    ] {
        _ = try await content.ensure(descriptor: item, kind: kind) { url in
            try data.write(to: url, options: .withoutOverwriting)
        }
    }
    let reference = try OCIReference.parse("alpine:latest")
    try await content.writeReference(ResolvedImage(
        reference: reference.normalized, manifestDigest: manifest.digest,
        configDigest: config.digest, layerDigests: [layer.digest],
        compressedBytes: Int64(configData.count + manifestData.count + layerData.count)))
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"oci-test","mode":"environment","profile":"lean",
    "image":{"kind":"oci","reference":"alpine:latest","platform":"linux/arm64"}}
    """.utf8)).spec
    let metadata = try await ContentStoreImageProcessMetadataProvider(content: content)
        .metadata(for: spec)
    #expect(metadata.process.entrypoint == ["/bin/app"])
    #expect(metadata.process.arguments == ["serve"])
    #expect(metadata.process.environment == ["A=1"])
    #expect(metadata.process.workingDirectory == "/srv")
    #expect(metadata.process.user == "1000:1000")
}
