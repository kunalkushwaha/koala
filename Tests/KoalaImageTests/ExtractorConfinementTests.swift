// L04B2: the real koala-image-extractor, started confined by ExtractorClient,
// inspects and builds a root from a tar layer; started unconfined, it refuses
// before reading its plan. Set L04B2_LEARN_SYSCALLS=1 to run the confined case
// with every syscall allowed (scripts/learn-extractor-syscalls.sh traces it).
#if os(Linux)
import Crypto
import Foundation
@_spi(Testing) import KoalaImage
import KoalaSystem
import Testing

/// A one-file-per-entry ustar archive.
private func tar(_ files: [(name: String, body: String)]) -> Data {
    var archive = Data()
    for file in files {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ value: String, _ offset: Int) { for (i, byte) in value.utf8.enumerated() { header[offset + i] = byte } }
        put(file.name, 0); put("0000644", 100); put("0000000", 108); put("0000000", 116)
        put(String(format: "%011o", file.body.utf8.count), 124); put(String(format: "%011o", 0), 136)
        header[156] = 0x30; put("ustar", 257); put("00", 263)
        for i in 148..<156 { header[i] = 0x20 }
        put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", 148)
        archive.append(contentsOf: header)
        var body = Data(file.body.utf8)
        body.append(Data(repeating: 0, count: (512 - body.count % 512) % 512))
        archive.append(body)
    }
    archive.append(Data(repeating: 0, count: 1024))
    return archive
}

private func productsFile(_ name: String) throws -> URL {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private struct Layer {
    let descriptors: [Int32]
    let plan: (Int32, Bool) -> ExtractionPlan
    let close: () -> Void
}

/// A one-layer plan over a real tar file: input, scratch and output descriptors.
private func layer(in root: URL) throws -> Layer {
    let archive = tar([("etc/koala-test", "confined\n"), ("hello.txt", "hello from the layer\n")])
    let digest = "sha256:" + SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
    let tarURL = root.appendingPathComponent("layer.tar")
    try archive.write(to: tarURL)
    let input = open(tarURL.path, O_RDONLY)
    let scratch = open(root.appendingPathComponent("scratch").path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
    let output = open(root.appendingPathComponent("root.ext4").path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
    let layer = ExtractionLayer(
        descriptor: OCIDescriptor(mediaType: "application/vnd.oci.image.layer.v1.tar", digest: digest,
                                  size: Int64(archive.count)),
        diffID: digest, inputDescriptor: input, scratchDescriptor: scratch)
    return Layer(
        descriptors: [input, scratch, output],
        plan: { out, inspect in
            ExtractionPlan(layers: [layer], outputDescriptor: inspect ? -1 : out, outputBytes: 128 * 1024 * 1024,  // the extractor's minimum
                           limits: ExtractionLimits(timeoutSeconds: 60))
        },
        close: { [input, scratch, output].forEach { Glibc.close($0) } })
}

@Suite(.serialized)
struct ExtractorConfinementTests {
    @Test func theConfinedExtractorInspectsAndBuildsARoot() async throws {
        let executable = try productsFile("koala-image-extractor")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try layer(in: root)
        defer { fixture.close() }
        let learning = ProcessInfo.processInfo.environment["L04B2_LEARN_SYSCALLS"] == "1"
        let client = ExtractorClient(executable: executable, workingDirectory: root.appendingPathComponent("work"),
                                     confined: true, syscalls: learning ? allSyscallNames() : nil)
        let inspected = try await client.run(plan: fixture.plan(fixture.descriptors[2], true),
                                             descriptors: Array(fixture.descriptors.prefix(2)), inspectOnly: true)
        #expect(inspected.entries == 2)
        let built = try await client.run(plan: fixture.plan(fixture.descriptors[2], false),
                                         descriptors: fixture.descriptors, inspectOnly: false)
        #expect(built.entries == 2 && built.layerDiffIDs == [fixture.plan(-1, true).layers[0].diffID])
        // An ext4 superblock: magic 0xEF53 at byte 1080.
        let disk = try FileHandle(forReadingFrom: root.appendingPathComponent("root.ext4"))
        defer { try? disk.close() }
        try disk.seek(toOffset: 1080)
        #expect(try disk.read(upToCount: 2) == Data([0x53, 0xEF]))
    }

    /// L08D2: an image of `maximumLayers` layers (96: 197 descriptors with
    /// the channels and diagnostics) starts confined. Linux's spawn took at
    /// most 64 before, so any image of more than 29 layers failed.
    @Test func theConfinedExtractorTakesTheMostLayers() async throws {
        let executable = try productsFile("koala-image-extractor")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = ExtractionLimits().maximumLayers
        var layers: [ExtractionLayer] = [], descriptors: [Int32] = []
        defer { descriptors.forEach { Glibc.close($0) } }
        for index in 0..<count {
            let archive = tar([("layer-\(index).txt", "layer \(index)\n")])
            let digest = "sha256:" + SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
            let tarURL = root.appendingPathComponent("layer-\(index).tar")
            try archive.write(to: tarURL)
            let input = open(tarURL.path, O_RDONLY)
            let scratch = open(root.appendingPathComponent("scratch-\(index)").path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            try #require(input >= 0 && scratch >= 0)
            descriptors += [input, scratch]
            layers.append(ExtractionLayer(
                descriptor: OCIDescriptor(mediaType: "application/vnd.oci.image.layer.v1.tar", digest: digest,
                                          size: Int64(archive.count)),
                diffID: digest, inputDescriptor: input, scratchDescriptor: scratch))
        }
        let output = open(root.appendingPathComponent("root.ext4").path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        try #require(output >= 0)
        descriptors.append(output)
        func plan(_ inspect: Bool) -> ExtractionPlan {
            ExtractionPlan(layers: layers, outputDescriptor: inspect ? -1 : output,
                           outputBytes: 128 * 1024 * 1024, limits: ExtractionLimits(timeoutSeconds: 120))
        }
        let client = ExtractorClient(executable: executable, workingDirectory: root.appendingPathComponent("work"),
                                     confined: true)
        let inspected = try await client.run(plan: plan(true), descriptors: Array(descriptors.dropLast()),
                                             inspectOnly: true)
        #expect(inspected.entries == count)
        let built = try await client.run(plan: plan(false), descriptors: descriptors, inspectOnly: false)
        #expect(built.entries == count && built.layerDiffIDs == layers.map(\.diffID))
        #expect(descriptors.count + 4 == 197)  // the plan, the result, stdout and stderr
    }

    /// L08F3: an extractor that is not the installed file is never started.
    @Test func anExtractorThatIsNotTheInstalledOneIsRefused() async throws {
        let executable = try productsFile("koala-image-extractor")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try layer(in: root)
        defer { fixture.close() }
        let client = ExtractorClient(executable: executable, workingDirectory: root.appendingPathComponent("work"),
                                     identifier: "sha256:" + String(repeating: "0", count: 64))
        do {
            _ = try await client.run(plan: fixture.plan(fixture.descriptors[2], true),
                                     descriptors: Array(fixture.descriptors.prefix(2)), inspectOnly: true)
            Issue.record("an extractor with another identity ran")
        } catch let error as ImageError {
            #expect("\(error)".contains("does not match its installed identity"), "\(error)")
        }
    }

    @Test func theExtractorRefusesToRunUnconfined() async throws {
        let executable = try productsFile("koala-image-extractor")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try layer(in: root)
        defer { fixture.close() }
        let client = ExtractorClient(executable: executable, workingDirectory: root.appendingPathComponent("work"),
                                     confined: false)
        do {
            _ = try await client.run(plan: fixture.plan(fixture.descriptors[2], true),
                                     descriptors: Array(fixture.descriptors.prefix(2)), inspectOnly: true)
            Issue.record("the unconfined extractor ran")
        } catch {
            #expect("\(error)".contains("not confined"), "\(error)")
        }
    }
}
#endif
