import Foundation
import KoalaSystem
import Testing

/// A fresh directory under the system temporary directory, resolved through
/// any symlink (macOS's /var is /private/var) so paths compare as the kernel
/// reports them.
private func scratch() throws -> URL {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
    let directory = base.appendingPathComponent("koala-system-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

/// L01A: the API server's peer check reads the connecting process's IDs.
@Test func peerCredentialsReportThisProcess() throws {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0)
    defer { LibC.close(pair[0]); LibC.close(pair[1]) }
    let peer = try #require(peerCredentials(pair[0]))
    #expect(peer.uid == getuid())
    #expect(peer.gid == getgid())
}

@Test func peerCredentialsFailOnANonSocket() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    #expect(peerCredentials(descriptor) == nil)
}

/// L01A: share grants compare a descriptor's path with the requested one.
@Test func descriptorPathFollowsTheOpenDirectory() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let inner = directory.appendingPathComponent("inner")
    try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
    let descriptor = LibC.open(inner.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    #expect(descriptorPath(descriptor) == inner.path)
    let moved = directory.appendingPathComponent("moved")
    #expect(rename(inner.path, moved.path) == 0)
    #expect(descriptorPath(descriptor) == moved.path)
    #expect(descriptorPath(descriptor) != inner.path)
}

@Test func descriptorPathIsNilForAClosedDescriptor() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    LibC.close(descriptor)
    #expect(descriptorPath(descriptor) == nil)
}

/// L01A: the template cache is replaced by an atomic exchange.
@Test func exchangePathsSwapsTwoDirectories() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first"), second = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    try Data("one".utf8).write(to: first.appendingPathComponent("marker"))
    try Data("two".utf8).write(to: second.appendingPathComponent("marker"))
    #expect(exchangePaths(first.path, second.path) == 0)
    #expect(try String(contentsOf: first.appendingPathComponent("marker"), encoding: .utf8) == "two")
    #expect(try String(contentsOf: second.appendingPathComponent("marker"), encoding: .utf8) == "one")
}

@Test func exchangePathsWithAMissingPathChangesNothing() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let present = directory.appendingPathComponent("present")
    let missing = directory.appendingPathComponent("missing")
    try FileManager.default.createDirectory(at: present, withIntermediateDirectories: false)
    try Data("kept".utf8).write(to: present.appendingPathComponent("marker"))
    #expect(exchangePaths(present.path, missing.path) == -1)
    #expect(errno == ENOENT)
    #expect(try String(contentsOf: present.appendingPathComponent("marker"), encoding: .utf8) == "kept")
    #expect(!FileManager.default.fileExists(atPath: missing.path))
}

@Test func fullSyncFlushesARegularFile() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("data")
    let descriptor = LibC.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    let bytes: [UInt8] = Array("durable".utf8)
    #expect(bytes.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress, $0.count) } == bytes.count)
    #expect(fullSync(descriptor) == 0)
}

@Test func modificationSecondsMatchesTheFile() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    var status = stat()
    #expect(lstat(directory.path, &status) == 0)
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
    let modified = try #require(attributes[.modificationDate] as? Date)
    #expect(modificationSeconds(status) == Int(modified.timeIntervalSince1970.rounded(.down)))
}

/// L01A: macOS keeps the device value it recorded before Linux support.
@Test func deviceNumberKeepsTheRecordedValue() {
    #if canImport(Darwin)
    #expect(deviceNumber(dev_t(-1)) == UInt64(UInt32.max))
    #expect(deviceNumber(dev_t(0x0100_0004)) == 0x0100_0004)
    #else
    #expect(deviceNumber(dev_t(0x1_0000_0004)) == 0x1_0000_0004)
    #endif
}

/// L01A: transfer and broker parsers refuse a JSON boolean where a number is due.
@Test func booleanNumbersAreToldApartFromZeroAndOne() throws {
    let text = #"{"t":true,"f":false,"one":1,"zero":0,"big":12345678901,"frac":1.5}"#
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    for key in ["t", "f"] {
        #expect(isBooleanNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
    for key in ["one", "zero", "big", "frac"] {
        #expect(!isBooleanNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
    #expect(isBooleanNumber(NSNumber(value: false)))
    #expect(!isBooleanNumber(NSNumber(value: Int8(1))))
}

/// L01A: a file deleted and recreated with the same bytes is not the same file,
/// even where the host hands it the same inode number.
@Test func replacementStampTellsARecreatedFileApart() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("artifact")
    try Data("same".utf8).write(to: file)
    var before = stat()
    #expect(lstat(file.path, &before) == 0)
    try FileManager.default.removeItem(at: file)
    try Data("same".utf8).write(to: file)
    var after = stat()
    #expect(lstat(file.path, &after) == 0)
    #if canImport(Darwin)
    #expect(replacementStamp(after) == nil)
    #expect(before.st_ino != after.st_ino)
    #else
    let first = try #require(replacementStamp(before)), second = try #require(replacementStamp(after))
    #expect(before.st_ino != after.st_ino || first != second)
    #endif
}
