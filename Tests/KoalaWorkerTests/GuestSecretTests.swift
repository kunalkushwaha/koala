import Darwin
import Foundation
import Testing
@testable import KoalaWorker

private let binding = GuestSecretBinding(vmID: "vm-1", runID: "run-1", specGeneration: 3)

private func material(_ values: [String] = ["alpha-secret", "beta-secret"]) -> GuestSecretMaterial {
    let targets: [GuestSecretTarget] = [.file(destination: "/run/secrets/a"),
                                        .environment(variable: "API_KEY"),
                                        .file(destination: "/run/secrets/c")]
    return GuestSecretMaterial(values.enumerated().map { index, value in
        (GuestSecretReference(name: "s\(index)", target: targets[index]), Array(value.utf8))
    })
}

private func entry(_ mode: UInt8, _ name: String, _ target: String, _ value: [UInt8]) -> [UInt8] {
    func field(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)] + bytes
    }
    let length = UInt32(value.count)
    return [mode] + field(name) + field(target)
        + [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]
        + value
}

private func bundle(_ entries: [[UInt8]], count: Int? = nil) -> [UInt8] {
    func field(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)] + bytes
    }
    let n = count ?? entries.count
    return Array("KSB1".utf8) + field("vm-1") + field("run-1") + [0, 0, 0, 0, 0, 0, 0, 3]
        + [UInt8(n >> 8), UInt8(n & 0xff)] + entries.flatMap { $0 }
}

@Test func secretBundleRoundTripsAndNeverDescribesValues() throws {
    let source = material()
    let encoded = try GuestSecretBundleCodec.encode(source, binding: binding)
    let (decodedBinding, decoded) = try GuestSecretBundleCodec.decode(encoded)
    #expect(decodedBinding == binding && decoded.references == source.references)
    #expect(decoded.withValue(at: 1) { String(decoding: $0, as: UTF8.self) } == "beta-secret")
    #expect(!"\(decoded)".contains("secret-") && !String(reflecting: decoded).contains("alpha"))
    decoded.clear(); decoded.clear()
    #expect(decoded.count == 2)
    // Cleared material is never encoded.
    #expect(throws: GuestSecretBundleError.invalid("value size")) {
        _ = try GuestSecretBundleCodec.encode(decoded, binding: binding)
    }
}

@Test func secretBundleRejectsEveryMalformedShape() throws {
    let valid = entry(1, "a", "/run/secrets/a", Array("v".utf8))
    let cases: [(String, [UInt8])] = [
        ("magic", Array("KSB2".utf8) + bundle([valid]).dropFirst(4)),
        ("trailing", bundle([valid]) + [0]),
        ("count", bundle([valid], count: 2)),
        ("too many", bundle(Array(repeating: valid, count: 33))),
        ("empty value", bundle([entry(1, "a", "/run/secrets/a", [])])),
        ("oversize value", bundle([entry(1, "a", "/run/secrets/a", Array(repeating: 1, count: 65_537))])),
        ("name", bundle([entry(1, "a:b", "/run/secrets/a", [1])])),
        ("reserved", bundle([entry(1, "a", "/run/koala-control/a", [1])])),
        ("relative", bundle([entry(1, "a", "run/secrets/a", [1])])),
        ("variable", bundle([entry(2, "a", "PATH", [1])])),
        ("mode", bundle([entry(3, "a", "/run/secrets/a", [1])])),
        ("duplicate destination", bundle([valid, entry(1, "b", "/run/secrets/a", [1])])),
        ("duplicate variable", bundle([entry(2, "a", "X", [1]), entry(2, "b", "X", [1])])),
        ("environment NUL", bundle([entry(2, "a", "X", [65, 0, 66])])),
        ("environment not UTF-8", bundle([entry(2, "a", "X", [0xff, 0xfe])])),
    ]
    for (label, bytes) in cases {
        #expect(throws: GuestSecretBundleError.self, "\(label)") {
            _ = try GuestSecretBundleCodec.decode(bytes)
        }
    }
    // Every strict prefix of a valid bundle is rejected.
    let full = bundle([valid, entry(2, "b", "TOKEN", Array("value".utf8))])
    _ = try GuestSecretBundleCodec.decode(full)
    for length in 0..<full.count {
        #expect(throws: GuestSecretBundleError.self) {
            _ = try GuestSecretBundleCodec.decode(Array(full.prefix(length)))
        }
    }
}

/// The device and inode a descriptor names, or nil when it is not open.
private func fileIdentity(_ descriptor: Int32) -> [UInt64]? {
    var status = stat()
    guard fstat(descriptor, &status) == 0 else { return nil }
    return [UInt64(UInt32(bitPattern: status.st_dev)), UInt64(status.st_ino)]
}

private func pipeWith(_ bytes: [UInt8]?, close writer: Bool = true) -> (Int32, Int32) {
    var ends: [Int32] = [-1, -1]
    precondition(pipe(&ends) == 0)
    if let bytes { _ = bytes.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) } }
    if writer { close(ends[1]); ends[1] = -1 }
    return (ends[0], ends[1])
}

@Test func secretInputAcceptsOnlyItsOwnCompleteBundleInTime() throws {
    let encoded = try GuestSecretBundleCodec.encode(material(), binding: binding)
    let (good, _) = pipeWith(encoded)
    let pipeIdentity = fileIdentity(good)
    #expect(try GuestSecretInput.read(descriptor: good, expected: binding).count == 2)
    // Closed: the number is free, or a test running in parallel has reused it
    // for another file. Comparing by number alone failed when it was reused.
    #expect(fcntl(good, F_GETFD) == -1 || fileIdentity(good) != pipeIdentity,
            "the descriptor is closed after reading")

    let (foreign, _) = pipeWith(encoded)
    #expect(throws: GuestSecretBundleError.invalid("binding")) {
        _ = try GuestSecretInput.read(descriptor: foreign, expected: GuestSecretBinding(
            vmID: "vm-1", runID: "run-2", specGeneration: 3))
    }
    let (truncated, _) = pipeWith(Array(encoded.dropLast()))
    #expect(throws: GuestSecretBundleError.invalid("truncated")) {
        _ = try GuestSecretInput.read(descriptor: truncated, expected: binding)
    }
    // A writer that never finishes is cut off at the deadline.
    let (late, writer) = pipeWith(Array(encoded.prefix(10)), close: false)
    defer { close(writer) }
    #expect(throws: GuestSecretBundleError.invalid("deadline")) {
        _ = try GuestSecretInput.read(descriptor: late, expected: binding, deadline: .milliseconds(300))
    }
    // A regular file is not a secret pipe.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("koala-secret-\(getpid())").path
    FileManager.default.createFile(atPath: path, contents: Data(encoded))
    defer { unlink(path) }
    let file = open(path, O_RDONLY)
    #expect(throws: GuestSecretBundleError.invalid("descriptor type")) {
        _ = try GuestSecretInput.read(descriptor: file, expected: binding)
    }
}
