import Foundation
import KoalaSystem
import Crypto
import KoalaConfiguration
import KoalaCore
@testable import KoalaExecution
import KoalaImage
import KoalaWorker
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
    #expect(resolved.environment == ["A": "override", "B": "last", "EMPTY": "", "HOME": "/work"])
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
    #expect(resolved.environment == ["PATH": "/bin", "VALUE": "request", "HOME": "/"])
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
    let deadlineResolved = try ProcessResolver.additional(
        image: OCIProcessConfiguration(),
        request: AdditionalExecutionInput(
            runID: "run", arguments: ["true"], timeoutSeconds: 1))
    #expect(deadlineResolved.argv == ["true"])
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
    "image":{"kind":"oci","reference":"alpine:latest","platform":"\(HostPlatform.guest)"}}
    """.utf8)).spec
    let metadata = try await ContentStoreImageProcessMetadataProvider(content: content)
        .metadata(for: spec)
    #expect(metadata.process.entrypoint == ["/bin/app"])
    #expect(metadata.process.arguments == ["serve"])
    #expect(metadata.process.environment == ["A=1"])
    #expect(metadata.process.workingDirectory == "/srv")
    #expect(metadata.process.user == "1000:1000")
}

// MARK: W10A: named users, groups and HOME

private let passwd = try! GuestPasswdDatabase(data: Data("""
# comment
root:x:0:0:root:/root:/bin/sh
not a valid line
node:x:1000:1000::/home/node:/bin/sh
app:x:1001:1002:App:/srv/app:/sbin/nologin
app:x:9:9::/dup:/bin/sh
relative:x:1003:1003::home:/bin/sh

""".utf8))
private let group = try! GuestGroupDatabase(data: Data("root:x:0:\nnode:x:1000:\nstaff:x:50:node\nbad\n".utf8))

private func resolveAs(_ user: String?, env: [String: String] = [:], users: GuestPasswdDatabase? = passwd,
                 groups: GuestGroupDatabase? = group) throws -> WorkerExecutionSpec {
    try ProcessResolver.additional(
        image: OCIProcessConfiguration(user: user),
        request: AdditionalExecutionInput(runID: "run", arguments: ["true"], environment: env),
        users: users, groups: groups)
}

@Test func selectorFormsResolveLikeDocker() throws {
    #expect(try resolveAs("node").user == "1000:1000")
    #expect(try resolveAs("app").user == "1001:1002")          // the first entry wins
    #expect(try resolveAs("node:staff").user == "1000:50")
    #expect(try resolveAs("node:7").user == "1000:7")
    #expect(try resolveAs("1000:staff").user == "1000:50")
    #expect(try resolveAs("42").user == "42")                  // numeric, unchanged
    #expect(try resolveAs("42:43").user == "42:43")
    #expect(try resolveAs("root").user == "0:0")
    #expect(try resolveAs(nil).user == nil)
    // root needs no passwd at all; other names do.
    #expect(try resolveAs("root", users: nil, groups: nil).user == "0:0")
    #expect(try resolveAs("root:root", users: nil, groups: nil).user == "0:0")
    #expect(throws: ProcessResolutionError.namedUserUnavailable) { try resolveAs("node", users: nil) }
    #expect(throws: ProcessResolutionError.namedUserUnavailable) { try resolveAs("node:staff", groups: nil) }
    #expect(throws: ProcessResolutionError.invalidUser) { try resolveAs("ghost") }
    #expect(throws: ProcessResolutionError.invalidUser) { try resolveAs("node:ghost") }
    for bad in ["a:b:c", ":1", "1:", "node\0"] {
        #expect(throws: ProcessResolutionError.invalidUser) { try resolveAs(bad) }
    }
}

@Test func homeComesFromPasswdUnlessSet() throws {
    #expect(try resolveAs("node").environment["HOME"] == "/home/node")
    #expect(try resolveAs("1000").environment["HOME"] == "/home/node")   // by uid
    #expect(try resolveAs("app").environment["HOME"] == "/srv/app")
    #expect(try resolveAs(nil).environment["HOME"] == "/root")
    #expect(try resolveAs("root", users: nil).environment["HOME"] == "/root")
    #expect(try resolveAs("4242").environment["HOME"] == "/")
    #expect(try resolveAs("relative").environment["HOME"] == "/")        // not absolute
    #expect(try resolveAs("node", env: ["HOME": "/x"]).environment["HOME"] == "/x")
    let image = try ProcessResolver.additional(
        image: OCIProcessConfiguration(environment: ["HOME=/from-image"], user: "node"),
        request: AdditionalExecutionInput(runID: "run", arguments: ["true"]), users: passwd)
    #expect(image.environment["HOME"] == "/from-image")
    let broker = try ProcessResolver.additional(
        image: OCIProcessConfiguration(user: "node"),
        request: AdditionalExecutionInput(runID: "run", arguments: ["true"]),
        users: passwd, broker: ["HOME": "/brokered"])
    #expect(broker.environment["HOME"] == "/brokered")
    // A request at the entry limit stays valid, without HOME.
    var full: [String: String] = [:]
    for index in 0..<ProcessResolver.maximumEnvironmentEntries { full["V\(index)"] = "x" }
    let atLimit = try resolveAs("node", env: full)
    #expect(atLimit.environment.count == ProcessResolver.maximumEnvironmentEntries && atLimit.environment["HOME"] == nil)
}
