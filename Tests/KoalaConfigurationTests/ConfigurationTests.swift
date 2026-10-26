import KoalaSystem
import Foundation
import KoalaConfiguration
import KoalaCore
import Testing

/// L06G1: the contract fixtures are written for linux/arm64. This host reads
/// them with its own guest platform (unchanged on an ARM64 host).
private func hostData(contentsOf url: URL) throws -> Data {
    let data = try Data(contentsOf: url)
    guard HostPlatform.guest != "linux/arm64" else { return data }
    return Data(String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest).utf8)
}

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func fixtureInstance(_ relative: String) throws -> Data {
    let data = try hostData(contentsOf: repositoryRoot.appendingPathComponent(relative))
    let wrapper = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try JSONSerialization.data(
        withJSONObject: try #require(wrapper["instance"]),
        options: [.sortedKeys, .withoutEscapingSlashes])
}

private func vmObject() throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/vm.json")) as? [String: Any])
}

private func encode(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func error(_ body: () throws -> Void) -> ConfigurationError? {
    do { try body(); return nil }
    catch let issue as ConfigurationError { return issue }
    catch { return nil }
}

@Test func validFrozenFixturesDecodeAndCanonicalize() throws {
    let vm = try ConfigurationParser.validate(fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/vm.json"))
    guard case .virtualMachine(let file) = vm.document else {
        Issue.record("expected VM configuration"); return
    }
    #expect(file.spec.name == "build")
    #expect(file.spec.profile == .lean)
    #expect(file.spec.process.timeout == .seconds(60))
    #expect(vm.checksStillNeeded == [.imageAndProfileCompatibility])
    #expect(try ConfigurationParser.validate(vm.canonicalData).canonicalData == vm.canonicalData)

    let daemon = try ConfigurationParser.validate(fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/daemon.json"))
    guard case .daemon(let settings) = daemon.document else {
        Issue.record("expected daemon configuration"); return
    }
    #expect(settings.settings.logs.perRunMiB == 16)
    #expect(settings.settings.diskAdmission.hostReservePercent == 2)
    #expect(daemon.checksStillNeeded.isEmpty)
}

@Test func minimalRawOCIDefaultsAndCatalogDefersResolution() throws {
    let minimal = try ConfigurationParser.validate(fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/vm-defaults.json"))
    guard case .virtualMachine(let raw) = minimal.document else {
        Issue.record("expected VM configuration"); return
    }
    #expect(raw.spec.profile == .lean)
    #expect(raw.spec.resources?.vcpus == 1)
    #expect(raw.spec.resources?.memoryMiB == 256)
    #expect(raw.spec.resources?.diskMiB == 1024)
    #expect(raw.spec.process.entrypoint == nil)
    #expect(raw.spec.process.timeout == .omitted)
    #expect(raw.spec.network.internet)
    #expect(raw.spec.network.allow.isEmpty)
    #expect(raw.spec.network.publish.isEmpty)
    #expect(raw.spec.shares.isEmpty)
    #expect(raw.spec.volumes.isEmpty)
    #expect(raw.spec.secrets.isEmpty)
    #expect(raw.spec.labels.isEmpty)
    #expect(try ConfigurationParser.validate(minimal.canonicalData).canonicalData == minimal.canonicalData)

    var catalogObject = try #require(JSONSerialization.jsonObject(with: fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/vm-defaults.json")) as? [String: Any])
    var catalogSpec = try #require(catalogObject["spec"] as? [String: Any])
    catalogSpec["image"] = [
        "kind": "catalog", "reference": "catalog:ubuntu", "platform": "\(HostPlatform.guest)",
    ]
    catalogObject["spec"] = catalogSpec
    let catalog = try ConfigurationParser.validate(try encode(catalogObject))
    guard case .virtualMachine(let unresolved) = catalog.document else {
        Issue.record("expected catalog VM configuration"); return
    }
    #expect(unresolved.spec.profile == nil)
    #expect(unresolved.spec.resources == nil)
    #expect(catalog.checksStillNeeded.contains(.imageAndProfileCompatibility))

    let canonical = try #require(JSONSerialization.jsonObject(with: catalog.canonicalData) as? [String: Any])
    let canonicalSpec = try #require(canonical["spec"] as? [String: Any])
    #expect(canonicalSpec["profile"] == nil)
    #expect(canonicalSpec["resources"] == nil)
    #expect(canonicalSpec["network"] != nil)
}

@Test func fileAndAPIPathsShareNormalizationAndDiagnostics() throws {
    let documentData = try fixtureInstance(
        "docs/contracts/fixtures/configuration/valid/vm-defaults.json")
    let document = try #require(
        JSONSerialization.jsonObject(with: documentData) as? [String: Any])
    let specData = try JSONSerialization.data(
        withJSONObject: try #require(document["spec"]), options: [.sortedKeys])
    let fromFile = try ConfigurationParser.validate(documentData)
    let fromAPI = try ConfigurationParser.validateVMSpec(specData)
    guard case .virtualMachine(let file) = fromFile.document else {
        Issue.record("expected VM configuration"); return
    }
    #expect(file.spec == fromAPI.spec)
    #expect(fromFile.checksStillNeeded == fromAPI.checksStillNeeded)

    var invalid = try #require(document["spec"] as? [String: Any])
    invalid["typo"] = true
    let apiIssue = error {
        _ = try ConfigurationParser.validateVMSpec(try encode(invalid))
    }
    var invalidDocument = document
    invalidDocument["spec"] = invalid
    let fileIssue = error {
        _ = try ConfigurationParser.validate(try encode(invalidDocument))
    }
    #expect(apiIssue?.code == fileIssue?.code)
    #expect(apiIssue?.pointer == "/typo")
    #expect(fileIssue?.pointer == "/spec/typo")
}

@Test func duplicateUnknownVersionAndSizeFailuresHavePointers() throws {
    let duplicate = Data(#"""
    {
      "apiVersion":"koala.dev/v1alpha1","kind":"DaemonConfiguration",
      "settings":{"logs":{"perRunMiB":1,"perRunMiB":2,"totalMiB":2,"completedRetentionHours":1},
      "diskAdmission":{"minimumHostReserveMiB":256,"hostReservePercent":2,"jobGrowthHeadroomMiB":0,"persistentGrowthHeadroomMiB":0}}
    }
    """#.utf8)
    let duplicateIssue = error { _ = try ConfigurationParser.validate(duplicate) }
    #expect(duplicateIssue?.code == "DUPLICATE_KEY")
    #expect(duplicateIssue?.pointer == "/settings/logs/perRunMiB")

    var unknown = try vmObject()
    unknown["typo"] = true
    let unknownIssue = error { _ = try ConfigurationParser.validate(try encode(unknown)) }
    #expect(unknownIssue?.code == "INVALID_CONFIGURATION")
    #expect(unknownIssue?.pointer == "/typo")

    var version = try vmObject()
    version["apiVersion"] = "koala.dev/v2"
    let versionIssue = error { _ = try ConfigurationParser.validate(try encode(version)) }
    #expect(versionIssue?.code == "UNSUPPORTED_VERSION")
    #expect(versionIssue?.pointer == "/apiVersion")

    let oversized = Data(repeating: 0x20, count: ConfigurationParser.maximumDocumentBytes + 1)
    #expect(error { _ = try ConfigurationParser.validate(oversized) }?.code == "DOCUMENT_TOO_LARGE")
}

@Test func inlineSecretsPeerGrantsAndInvalidTypesFailBeforeDecode() throws {
    let inline = try fixtureInstance(
        "docs/contracts/fixtures/configuration/invalid/inline-secret.json")
    let inlineIssue = error { _ = try ConfigurationParser.validate(inline) }
    #expect(inlineIssue?.code == "INVALID_SPEC")
    #expect(inlineIssue?.pointer == "/spec/secrets/0/value")

    var peer = try vmObject()
    var spec = try #require(peer["spec"] as? [String: Any])
    var network = try #require(spec["network"] as? [String: Any])
    network["allow"] = [["kind": "vm-service", "address": "peer", "protocol": "tcp", "ports": [80]]]
    spec["network"] = network; peer["spec"] = spec
    let peerIssue = error { _ = try ConfigurationParser.validate(try encode(peer)) }
    #expect(peerIssue?.pointer == "/spec/network/allow/0/kind")

    var typed = try vmObject()
    var typedSpec = try #require(typed["spec"] as? [String: Any])
    var resources = try #require(typedSpec["resources"] as? [String: Any])
    resources["vcpus"] = 1.5
    typedSpec["resources"] = resources; typed["spec"] = typedSpec
    #expect(error { _ = try ConfigurationParser.validate(try encode(typed)) }?.pointer == "/spec/resources/vcpus")

    var nested = try vmObject()
    var nestedSpec = try #require(nested["spec"] as? [String: Any])
    var nestedNetwork = try #require(nestedSpec["network"] as? [String: Any])
    nestedNetwork["typo"] = true
    nestedSpec["network"] = nestedNetwork; nested["spec"] = nestedSpec
    #expect(error { _ = try ConfigurationParser.validate(try encode(nested)) }?.pointer == "/spec/network/typo")
}

@Test func schemaIntegerNumbersAcceptOnlyExactIntegralValues() throws {
    let exact = Data(#"""
    {
      "apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine",
      "spec":{"name":"exact","mode":"environment","profile":"lean",
      "image":{"kind":"oci","reference":"alpine:3","platform":"\#(HostPlatform.guest)"},
      "resources":{"vcpus":1.0,"memoryMiB":256e0,"diskMiB":1024.0}}
    }
    """#.utf8)
    let validated = try ConfigurationParser.validate(exact)
    guard case .virtualMachine(let file) = validated.document else {
        Issue.record("expected VM"); return
    }
    #expect(file.spec.resources?.vcpus == 1)
    #expect(file.spec.resources?.memoryMiB == 256)
    #expect(file.spec.resources?.diskMiB == 1024)

    let fractional = Data(String(decoding: exact, as: UTF8.self)
        .replacingOccurrences(of: "\"vcpus\":1.0", with: "\"vcpus\":1.5").utf8)
    #expect(error { _ = try ConfigurationParser.validate(fractional) }?.pointer
        == "/spec/resources/vcpus")
}

@Test func schemaLengthsCountUnicodeCodePoints() throws {
    var object = try vmObject()
    var spec = try #require(object["spec"] as? [String: Any])
    spec["labels"] = ["text": String(repeating: "e\u{301}", count: 129)]
    object["spec"] = spec
    #expect(error { _ = try ConfigurationParser.validate(try encode(object)) }?.pointer
        == "/spec/labels/text")

    var trailingNewline = try vmObject()
    var newlineSpec = try #require(trailingNewline["spec"] as? [String: Any])
    newlineSpec["name"] = "valid-name\n"
    trailingNewline["spec"] = newlineSpec
    #expect(error { _ = try ConfigurationParser.validate(try encode(trailingNewline)) }?.pointer
        == "/spec/name")
}

@Test func omissionNullAndExplicitEmptyRemainDistinct() throws {
    var object = try vmObject()
    var spec = try #require(object["spec"] as? [String: Any])
    spec["mode"] = "environment"
    spec["process"] = [
        "entrypoint": [String](), "arguments": [String](), "environment": [String: String](),
        "terminal": true, "timeoutSeconds": NSNull(),
    ]
    object["spec"] = spec
    let result = try ConfigurationParser.validate(try encode(object))
    guard case .virtualMachine(let file) = result.document else {
        Issue.record("expected VM"); return
    }
    #expect(file.spec.process.entrypoint == [])
    #expect(file.spec.process.arguments == [])
    #expect(file.spec.process.timeout == .unlimited)

    var omittedObject = object
    var omittedSpec = try #require(omittedObject["spec"] as? [String: Any])
    var process = try #require(omittedSpec["process"] as? [String: Any])
    process.removeValue(forKey: "timeoutSeconds")
    omittedSpec["process"] = process; omittedObject["spec"] = omittedSpec
    let omitted = try ConfigurationParser.validate(try encode(omittedObject))
    guard case .virtualMachine(let omittedFile) = omitted.document else {
        Issue.record("expected VM"); return
    }
    #expect(omittedFile.spec.process.timeout == .omitted)
    #expect(result.canonicalData != omitted.canonicalData)
}

@Test func semanticPathsMountsAndDaemonBudgetsFailClosed() throws {
    var relative = try vmObject()
    var relativeSpec = try #require(relative["spec"] as? [String: Any])
    relativeSpec["shares"] = [["source": "~/src", "destination": "/src", "readOnly": true]]
    relative["spec"] = relativeSpec
    #expect(error { _ = try ConfigurationParser.validate(try encode(relative)) }?.pointer == "/spec/shares/0/source")

    var overlap = try vmObject()
    var overlapSpec = try #require(overlap["spec"] as? [String: Any])
    overlapSpec["shares"] = [["source": "/tmp/source", "destination": "/workspace", "readOnly": true]]
    overlapSpec["volumes"] = [["name": "data", "destination": "/workspace/data", "readOnly": false]]
    overlap["spec"] = overlapSpec
    #expect(error { _ = try ConfigurationParser.validate(try encode(overlap)) }?.pointer == "/spec/volumes/0/destination")

    var reserved = try vmObject()
    var reservedSpec = try #require(reserved["spec"] as? [String: Any])
    reservedSpec["volumes"] = [[
        "name": "data", "destination": "/var/lib/koala", "readOnly": false,
    ]]
    reserved["spec"] = reservedSpec
    #expect(error {
        _ = try ConfigurationParser.validate(try encode(reserved))
    }?.pointer == "/spec/volumes/0/destination")

    var repeatedSource = try vmObject()
    var repeatedSpec = try #require(repeatedSource["spec"] as? [String: Any])
    repeatedSpec["shares"] = [
        ["source": "/tmp/source", "destination": "/one", "readOnly": true],
        ["source": "/tmp/source", "destination": "/two", "readOnly": true],
    ]
    repeatedSource["spec"] = repeatedSpec
    _ = try ConfigurationParser.validate(try encode(repeatedSource))

    let daemonData = try fixtureInstance("docs/contracts/fixtures/configuration/valid/daemon.json")
    var daemon = try #require(JSONSerialization.jsonObject(with: daemonData) as? [String: Any])
    var settings = try #require(daemon["settings"] as? [String: Any])
    var logs = try #require(settings["logs"] as? [String: Any])
    logs["perRunMiB"] = 300; logs["totalMiB"] = 256
    settings["logs"] = logs; daemon["settings"] = settings
    let daemonIssue = error { _ = try ConfigurationParser.validate(try encode(daemon)) }
    #expect(daemonIssue?.code == "INVALID_CONFIGURATION")
    #expect(daemonIssue?.pointer == "/settings/logs/totalMiB")
}

@Test func daemonFileIdentityAndAbsentDefaultsAreEnforced() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-w07a-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let missing = try ConfigurationFileLoader.loadDaemonConfiguration(at: root.appendingPathComponent("missing.json"))
    guard case .daemon(let defaults) = missing.document else { Issue.record("expected defaults"); return }
    #expect(defaults.settings.logs.totalMiB == 256)

    let file = root.appendingPathComponent("config.json")
    try fixtureInstance("docs/contracts/fixtures/configuration/valid/daemon.json").write(to: file)
    #expect(chmod(file.path, 0o644) == 0)
    #expect(error { _ = try ConfigurationFileLoader.loadDaemonConfiguration(at: file) }?.code == "INSECURE_CONFIGURATION_FILE")
    #expect(chmod(file.path, 0o600) == 0)
    #expect(try ConfigurationFileLoader.loadDaemonConfiguration(at: file).canonicalData.count > 0)
    #expect(chmod(file.path, 0o1600) == 0)
    #expect(error { _ = try ConfigurationFileLoader.loadDaemonConfiguration(at: file) }?.code
        == "INSECURE_CONFIGURATION_FILE")
    #expect(chmod(file.path, 0o600) == 0)

    let link = root.appendingPathComponent("link.json")
    #expect(symlink(file.path, link.path) == 0)
    #expect(error { _ = try ConfigurationFileLoader.loadDaemonConfiguration(at: link) }?.code == "CONFIGURATION_IO")

    let oversized = root.appendingPathComponent("oversized.json")
    try Data(repeating: 0x20, count: ConfigurationParser.maximumDocumentBytes + 1)
        .write(to: oversized)
    #expect(error { _ = try ConfigurationFileLoader.load(at: oversized) }?.code == "DOCUMENT_TOO_LARGE")
}

@Test func portableExportPinsArtifactsAndKeepsOnlySecretReferences() throws {
    var object = try vmObject()
    var spec = try #require(object["spec"] as? [String: Any])
    spec["secrets"] = [["name": "build-token", "destination": "/run/secrets/token", "mode": "file"]]
    object["spec"] = spec
    let validated = try ConfigurationParser.validate(try encode(object))
    guard case .virtualMachine(let file) = validated.document else { Issue.record("expected VM"); return }
    let imageDigest = "sha256:" + String(repeating: "a", count: 64)
    let runtimeDigest = "sha256:" + String(repeating: "b", count: 64)
    let exported = try PortableVMExport.encode(
        file,
        resolvedProfile: try #require(file.spec.profile),
        resolvedResources: try #require(file.spec.resources),
        resolvedImageDigest: imageDigest, runtimeBundleDigest: runtimeDigest)
    let text = String(decoding: exported, as: UTF8.self)
    #expect(text.contains(imageDigest))
    #expect(text.contains(runtimeDigest))
    #expect(text.contains("build-token"))
    #expect(!text.contains("credential"))
    #expect(!text.contains("observation"))
    #expect(try ConfigurationParser.validate(exported).canonicalData == exported)
}

@Test func strictCoreParserReportsNestedPointerAndApiCompatibleCanonicalForm() throws {
    #expect(throws: StrictJSONDocumentError.duplicateKey(pointer: "/a/b")) {
        _ = try StrictJSONDocument.parse(Data(#"{"a":{"b":1,"b":2}}"#.utf8))
    }
    let first = try StrictJSONDocument.parse(Data(#"{"z":2,"a":"✓"}"#.utf8))
    let second = try StrictJSONDocument.parse(Data(#"{"a":"\u2713","z":2}"#.utf8))
    #expect(first.canonicalData == second.canonicalData)
}

@Test func malformedUTF8DepthNumbersAndTrailingDataFailBoundedly() throws {
    #expect(error {
        _ = try ConfigurationParser.validate(Data([0x7b, 0x22, 0x78, 0x22, 0x3a, 0xff, 0x7d]))
    }?.code == "INVALID_UTF8")

    let tooDeep = Data((String(repeating: "[", count: 66)
        + "0" + String(repeating: "]", count: 66)).utf8)
    #expect(error { _ = try ConfigurationParser.validate(tooDeep) }?.code == "INVALID_JSON")
    #expect(error { _ = try ConfigurationParser.validate(Data("1e999".utf8)) }?.code == "INVALID_JSON")
    #expect(error { _ = try ConfigurationParser.validate(Data("{} {}".utf8)) }?.code == "INVALID_JSON")
    #expect(error { _ = try ConfigurationParser.validate(Data(#"{"x":"\uD800"}"#.utf8)) }?.code == "INVALID_JSON")
}

@Test func secretReferencesMustBeStorableAndAvoidControlPaths() throws {
    func issue(_ secrets: [[String: String]], environment: [String: String]? = nil) throws
        -> ConfigurationError? {
        var object = try vmObject()
        var spec = try #require(object["spec"] as? [String: Any])
        spec["secrets"] = secrets
        if let environment {
            var process = spec["process"] as? [String: Any] ?? [:]
            process["environment"] = environment
            spec["process"] = process
        }
        object["spec"] = spec
        return error { _ = try ConfigurationParser.validate(try encode(object)) }
    }
    #expect(try issue([
        ["name": "db.token-1_x", "mode": "file", "destination": "/run/secrets/db"],
        ["name": "api", "mode": "environment", "variable": "API_KEY"],
    ]) == nil)
    let rejected: [([String: String], String)] = [
        (["name": "team:token", "mode": "file", "destination": "/run/secrets/t"], "/spec/secrets/0/name"),
        (["name": "t", "mode": "file", "destination": "/run/koala-control/t"], "/spec/secrets/0/destination"),
        (["name": "t", "mode": "file", "destination": "/var/lib/koala/transfers/x"], "/spec/secrets/0/destination"),
        (["name": "t", "mode": "file", "destination": "/var"], "/spec/secrets/0/destination"),
        (["name": "t", "mode": "file", "destination": "/proc/self/environ"], "/spec/secrets/0/destination"),
        (["name": "t", "mode": "file", "destination": "/run/secrets/a\tb"], "/spec/secrets/0/destination"),
        (["name": "t", "mode": "environment", "variable": "PATH"], "/spec/secrets/0/variable"),
        (["name": "t", "mode": "environment", "variable": "KOALA_RUN"], "/spec/secrets/0/variable"),
    ]
    for (secret, pointer) in rejected {
        let found = try issue([secret])
        #expect(found?.code == "INVALID_SPEC" && found?.pointer == pointer, "\(secret)")
    }
    let ambiguous = try issue([["name": "t", "mode": "environment", "variable": "TOKEN"]],
                              environment: ["TOKEN": "plain"])
    #expect(ambiguous?.pointer == "/spec/secrets/0/variable")
}

// S01B1: publication defaults to loopback and states broader exposure.
private func publishing(_ entries: [[String: Any]]) throws -> Data {
    var document = try vmObject()
    var spec = try #require(document["spec"] as? [String: Any])
    var network = try #require(spec["network"] as? [String: Any])
    network["publish"] = entries
    spec["network"] = network
    return try encode(spec)
}

@Test func publicationDefaultsToLoopbackAndNormalizesExposure() throws {
    let validated = try ConfigurationParser.validateVMSpec(try publishing([
        ["protocol": "tcp", "hostPort": 8080, "guestPort": 80],
        ["protocol": "tcp", "hostAddress": "::1", "hostPort": 8080, "guestPort": 80],
        ["protocol": "udp", "scope": "lan", "hostAddress": "0.0.0.0", "hostPort": 0, "guestPort": 53],
        ["protocol": "tcp", "scope": "lan", "hostAddress": "192.168.1.20", "hostPort": 2222, "guestPort": 22],
    ]))
    let ports = validated.spec.network.publish
    #expect(ports.map(\.hostAddress) == ["127.0.0.1", "::1", "0.0.0.0", "192.168.1.20"])
    #expect(ports.map(\.scope) == ["loopback", "loopback", "lan", "lan"])
    let canonical = try #require(JSONSerialization.jsonObject(with: validated.canonicalData) as? [String: Any])
    let stored = try #require((canonical["network"] as? [String: Any])?["publish"] as? [[String: Any]])
    #expect(stored[0]["hostAddress"] as? String == "127.0.0.1" && stored[0]["scope"] as? String == "loopback",
            "the stored spec states the resolved exposure")
}

@Test func publicationRefusalsCarryPointers() throws {
    let cases: [([String: Any], String)] = [
        (["protocol": "tcp", "hostAddress": "0.0.0.0", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "hostAddress": "192.168.1.20", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "scope": "lan", "hostAddress": "127.0.0.1", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "scope": "lan", "hostAddress": "::1", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "scope": "lan", "hostAddress": "169.254.3.4", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "udp", "scope": "lan", "hostAddress": "239.1.1.1", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "scope": "lan", "hostAddress": "::", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "hostAddress": "localhost", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "hostAddress": "127.0.0.01", "hostPort": 1, "guestPort": 1], "/network/publish/0/hostAddress"),
        (["protocol": "tcp", "scope": "public", "hostPort": 1, "guestPort": 1], "/network/publish/0/scope"),
        (["protocol": "tcp", "hostPort": 1, "guestPort": 0], "/network/publish/0/guestPort"),
    ]
    for (entry, pointer) in cases {
        let issue = error { _ = try ConfigurationParser.validateVMSpec(try publishing([entry])) }
        #expect(issue?.pointer == pointer, "\(entry): \(String(describing: issue))")
    }
    for pair in [
        [["protocol": "tcp", "hostPort": 9000, "guestPort": 1], ["protocol": "tcp", "hostPort": 9000, "guestPort": 2]],
        [["protocol": "udp", "hostPort": 9000, "guestPort": 1],
         ["protocol": "udp", "scope": "lan", "hostAddress": "0.0.0.0", "hostPort": 9000, "guestPort": 2]],
    ] as [[[String: Any]]] {
        let issue = error { _ = try ConfigurationParser.validateVMSpec(try publishing(pair)) }
        #expect(issue?.pointer == "/network/publish/1")
    }
    // Different protocols, families and kernel-chosen ports do not overlap.
    _ = try ConfigurationParser.validateVMSpec(try publishing([
        ["protocol": "tcp", "hostPort": 9000, "guestPort": 1], ["protocol": "udp", "hostPort": 9000, "guestPort": 1],
        ["protocol": "tcp", "hostAddress": "::1", "hostPort": 9000, "guestPort": 1],
        ["protocol": "tcp", "hostPort": 0, "guestPort": 1], ["protocol": "tcp", "hostPort": 0, "guestPort": 2],
    ]))
}

/// L06G1: a spec names this host's guest platform; another is refused, with
/// its name.
@Test func onlyTheHostsGuestPlatformIsAccepted() throws {
    let other = HostPlatform.guestArchitecture == "amd64" ? "linux/arm64" : "linux/amd64"
    func spec(_ platform: String) -> Data {
        Data(#"{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"p","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"alpine:3","platform":"\#(platform)"}}}"#.utf8)
    }
    _ = try ConfigurationParser.validate(spec(HostPlatform.guest))
    do {
        _ = try ConfigurationParser.validate(spec(other))
        Issue.record("\(other) was accepted")
    } catch let error as ConfigurationError {
        #expect(error.pointer == "/spec/image/platform" && error.message == "Only \(HostPlatform.guest) is supported.")
    }
}
