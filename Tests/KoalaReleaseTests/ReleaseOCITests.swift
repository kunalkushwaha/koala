import Crypto
#if canImport(Darwin)
import Darwin
#endif
import Foundation
@testable import KoalaRelease
import Testing

private func scratch(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/r01c-\(tag)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private func allocatedBytes(_ url: URL) -> Int64 {
    var status = stat(); lstat(url.path, &status); return Int64(status.st_blocks) * 512
}

@Test func chunkedCompressionRoundTripsAndStaysSparse() throws {
    let root = try scratch("chunks"); defer { try? FileManager.default.removeItem(at: root) }
    // 96 MiB logical: random data around a 64 MiB hole, so compressed output
    // still needs more than one 32 MiB chunk and the hole must survive.
    let source = root.appendingPathComponent("image.ext4")
    FileManager.default.createFile(atPath: source.path, contents: nil)
    let handle = try FileHandle(forWritingTo: source)
    var generator = SystemRandomNumberGenerator()
    let random = { (count: Int) -> Data in Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }) }
    try handle.write(contentsOf: random(20 * 1_048_576))
    try handle.seek(toOffset: 84 * 1_048_576)
    try handle.write(contentsOf: random(12 * 1_048_576))
    try handle.close()

    let chunks = try ReleaseOCI.compress(source, into: root.appendingPathComponent("blob"))
    #expect(chunks.count == 2, "32 MiB of incompressible data needs two chunks")
    #expect(try chunks.allSatisfy { try ReleaseFiles.size($0) <= Int64(ReleaseOCI.maximumChunkBytes) })
    let restored = root.appendingPathComponent("restored.ext4")
    try ReleaseOCI.decompress(chunks, to: restored)
    #expect(try ReleaseFiles.sha256(restored) == ReleaseFiles.sha256(source), "byte-identical")
    #expect(try ReleaseFiles.size(restored) == 96 * 1_048_576)
    #expect(allocatedBytes(restored) < 40 * 1_048_576, "the 64 MiB zero run is a hole")
}

@Test func emptyAndTruncatedStreams() throws {
    let root = try scratch("edge"); defer { try? FileManager.default.removeItem(at: root) }
    let empty = root.appendingPathComponent("empty")
    FileManager.default.createFile(atPath: empty.path, contents: Data())
    let chunks = try ReleaseOCI.compress(empty, into: root.appendingPathComponent("e"))
    #expect(chunks.count == 1)
    try ReleaseOCI.decompress(chunks, to: root.appendingPathComponent("empty.out"))
    #expect(try ReleaseFiles.size(root.appendingPathComponent("empty.out")) == 0)

    let text = root.appendingPathComponent("text")
    try Data(String(repeating: "koala runtime ", count: 50_000).utf8).write(to: text)
    let parts = try ReleaseOCI.compress(text, into: root.appendingPathComponent("t"))
    let data = try Data(contentsOf: parts[0])
    try data.prefix(data.count / 2).write(to: parts[0])
    #expect(throws: ReleaseError.self, "a truncated stream is refused") {
        try ReleaseOCI.decompress(parts, to: root.appendingPathComponent("text.out"))
    }
}
