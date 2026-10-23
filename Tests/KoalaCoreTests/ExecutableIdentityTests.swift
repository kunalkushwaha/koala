// L08F3: a helper's identity is its file's SHA-256, checked on the opened file.
import Crypto
import Foundation
import KoalaCore
import Testing

private func program(_ body: String) throws -> (URL, String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kei-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let file = directory.appendingPathComponent("helper")
    try Data(body.utf8).write(to: file)
    _ = chmod(file.path, 0o700)
    let digest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
    return (file, "sha256:" + digest)
}

@Test func theInstalledFileMatchesItsIdentity() throws {
    let (file, identifier) = try program("#!/bin/sh\nexit 0\n")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try ExecutableIdentity.verify(path: file.path, identifier: identifier)
}

@Test func oneChangedByteIsRefused() throws {
    let (file, identifier) = try program("#!/bin/sh\nexit 0\n")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd(); try handle.write(contentsOf: Data("x".utf8)); try handle.close()
    #expect(throws: ExecutableIdentityError("digest mismatch")) {
        try ExecutableIdentity.verify(path: file.path, identifier: identifier)
    }
}

@Test func linksWritableFilesAndBadIdentifiersAreRefused() throws {
    let (file, identifier) = try program("#!/bin/sh\nexit 0\n")
    let directory = file.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    #expect(throws: ExecutableIdentityError.self) { try ExecutableIdentity.verify(path: link.path, identifier: identifier) }
    _ = chmod(file.path, 0o720)
    #expect(throws: ExecutableIdentityError("unsafe executable")) {
        try ExecutableIdentity.verify(path: file.path, identifier: identifier)
    }
    _ = chmod(file.path, 0o700)
    for bad in ["", "sha256:", "sha256:" + String(repeating: "A", count: 64), "md5:" + String(repeating: "0", count: 64)] {
        #expect(throws: ExecutableIdentityError("identifier or path"), "\(bad)") {
            try ExecutableIdentity.verify(path: file.path, identifier: bad)
        }
    }
    #expect(throws: ExecutableIdentityError("identifier or path")) {
        try ExecutableIdentity.verify(path: "relative/helper", identifier: identifier)
    }
}
