#if os(Linux)
import Crypto
import Foundation
import Glibc
@testable import KoalaRuntime
import Testing

// L06B: the Linux process-identity reader and executable verifier, on the
// real host and on fixture /proc trees.

private func scratch(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-l06b-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
}

private let bootA = "a047638b-f8c5-4b25-9aae-44b0bf6b4ae7"
private let bootB = "0b9e1f6c-3c2d-4c71-9a55-7d1e2f3a4b5c"

/// A `/proc/<pid>/stat` line with `comm` and start time; the other fields are 0.
private func statLine(pid: Int32, comm: String, start: UInt64) -> String {
    statLine(pid: pid, comm: comm, startField: String(start))
}

private func statLine(pid: Int32, comm: String, startField: String) -> String {
    var fields = [String](repeating: "0", count: 50)
    fields[0] = "S"
    fields[19] = startField
    return "\(pid) (\(comm)) " + fields.joined(separator: " ") + "\n"
}

private struct FixtureProc {
    let root: URL
    init(boot: String? = bootA) throws {
        root = try scratch("proc")
        if let boot { try write("sys/kernel/random/boot_id", boot + "\n") }
    }
    func write(_ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    var reader: LinuxWorkerProcessIdentityReader { LinuxWorkerProcessIdentityReader(proc: root.path) }
}

// MARK: Process identity

@Test func liveProcessIdentityIsStable() throws {
    let reader = LinuxWorkerProcessIdentityReader()
    let first = try #require(try reader.identity(pid: getpid()))
    #expect(try reader.identity(pid: getpid()) == first)
    let parts = first.split(separator: ":")
    #expect(parts.count == 2 && parts[0].utf8.count == 36 && UInt64(parts[1]) != nil, "\(first)")
    #expect(try defaultWorkerProcessIdentityReader().identity(pid: getpid()) == first)
}

@Test func anExitedProcessHasNoIdentity() throws {
    let reader = LinuxWorkerProcessIdentityReader()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    let pid = child.processIdentifier
    let live = try #require(try reader.identity(pid: pid))
    #expect(live != (try reader.identity(pid: getpid())))
    child.terminate()
    child.waitUntilExit()
    #expect(try reader.identity(pid: pid) == nil)
    #expect(try reader.identity(pid: 0) == nil)
    #expect(try reader.identity(pid: -1) == nil)
}

/// The same pid with a later start time (pid reuse), or after a reboot, is a
/// different identity.
@Test func pidReuseAndRebootChangeTheIdentity() throws {
    let proc = try FixtureProc()
    defer { try? FileManager.default.removeItem(at: proc.root) }
    try proc.write("4242/stat", statLine(pid: 4242, comm: "koala-manager", start: 1000))
    let original = try proc.reader.identity(pid: 4242)
    #expect(original == "\(bootA):1000")
    try proc.write("4242/stat", statLine(pid: 4242, comm: "koala-manager", start: 1001))
    #expect(try proc.reader.identity(pid: 4242) == "\(bootA):1001")
    try proc.write("4242/stat", statLine(pid: 4242, comm: "koala-manager", start: 1000))
    try proc.write("sys/kernel/random/boot_id", bootB + "\n")
    #expect(try proc.reader.identity(pid: 4242) == "\(bootB):1000")
    #expect(try proc.reader.identity(pid: 4243) == nil)
}

/// `comm` may hold spaces and parentheses; fields count after the last `)`.
@Test func commWithSpacesAndParenthesesParses() throws {
    let proc = try FixtureProc()
    defer { try? FileManager.default.removeItem(at: proc.root) }
    try proc.write("7/stat", statLine(pid: 7, comm: "a) b (c) 99 ", start: 555))
    #expect(try proc.reader.identity(pid: 7) == "\(bootA):555")
}

@Test func malformedOrUnreadableProcThrows() throws {
    let proc = try FixtureProc()
    defer { try? FileManager.default.removeItem(at: proc.root) }
    for text in ["", "7 (x) S 1 2 3\n", "7 x S " + String(repeating: "0 ", count: 50),
                 statLine(pid: 7, comm: "x", startField: "-1"), statLine(pid: 7, comm: "x", startField: "1e3")] {
        try proc.write("7/stat", text)
        #expect(throws: RuntimeProcessError.process("process identity unreadable")) {
            _ = try proc.reader.identity(pid: 7)
        }
    }
    try proc.write("7/stat", statLine(pid: 7, comm: "x", start: 9))
    for boot in ["", "not-a-uuid", bootA.uppercased()] {
        try proc.write("sys/kernel/random/boot_id", boot)
        #expect(throws: RuntimeProcessError.process("boot identity unavailable")) {
            _ = try proc.reader.identity(pid: 7)
        }
    }
    try proc.write("sys/kernel/random/boot_id", bootA)
    // A stat file the reader may not open is an error, not "no process".
    if geteuid() != 0 {
        #expect(chmod(proc.root.appendingPathComponent("7/stat").path, 0) == 0)
        #expect(throws: RuntimeProcessError.process("process identity read errno \(EACCES)")) {
            _ = try proc.reader.identity(pid: 7)
        }
    }
}

@Test func startTimeParserReadsField22() {
    #expect(LinuxWorkerProcessIdentityReader.startTime(stat: statLine(pid: 1, comm: "init", start: 12345)) == 12345)
    #expect(LinuxWorkerProcessIdentityReader.startTime(stat: "no parenthesis") == nil)
}

// MARK: Executable verification

private func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// An executable owned by the user, mode 0755, and its identifier.
private func executable(in directory: URL, _ contents: String = "#!/bin/sh\nexit 0\n") throws -> (URL, String) {
    let url = directory.appendingPathComponent("koala-manager")
    let data = Data(contents.utf8)
    try data.write(to: url)
    #expect(chmod(url.path, 0o755) == 0)
    return (url, digest(data))
}

@Test func theRightDigestPasses() throws {
    let directory = try scratch("verify")
    defer { try? FileManager.default.removeItem(at: directory) }
    let (url, identifier) = try executable(in: directory)
    try DigestWorkerExecutableVerifier().verify(executable: url, identifier: identifier)
    try defaultWorkerExecutableVerifier().verify(executable: url, identifier: identifier)
}

@Test func aChangedFileOrWrongDigestIsRefused() throws {
    let directory = try scratch("mismatch")
    defer { try? FileManager.default.removeItem(at: directory) }
    let (url, identifier) = try executable(in: directory)
    let verifier = DigestWorkerExecutableVerifier()
    #expect(throws: RuntimeProcessError.codeIdentity("digest mismatch")) {
        try verifier.verify(executable: url, identifier: digest(Data("other".utf8)))
    }
    // One byte changed.
    let handle = try FileHandle(forUpdating: url)
    try handle.seek(toOffset: 10)
    try handle.write(contentsOf: Data("X".utf8))
    try handle.close()
    #expect(throws: RuntimeProcessError.codeIdentity("digest mismatch")) {
        try verifier.verify(executable: url, identifier: identifier)
    }
}

@Test func aMalformedIdentifierOrRelativePathIsRefused() throws {
    let directory = try scratch("identifier")
    defer { try? FileManager.default.removeItem(at: directory) }
    let (url, identifier) = try executable(in: directory)
    let hex = String(identifier.dropFirst(7))
    let verifier = DigestWorkerExecutableVerifier()
    for bad in ["", "dev.koala.manager", hex, "sha256:" + hex.uppercased(), "sha256:" + hex.dropLast(),
                "sha256:" + hex + "0", "sha512:" + hex, "sha256:" + hex.dropLast() + "g"] {
        #expect(throws: RuntimeProcessError.codeIdentity("identifier or path"), "\(bad)") {
            try verifier.verify(executable: url, identifier: bad)
        }
    }
    #expect(throws: RuntimeProcessError.codeIdentity("identifier or path")) {
        // URL(fileURLWithPath:) would resolve against the working directory.
        try verifier.verify(executable: try #require(URL(string: "koala-manager")), identifier: identifier)
    }
}

@Test func anUnsafeFileIsRefused() throws {
    let directory = try scratch("unsafe")
    defer { try? FileManager.default.removeItem(at: directory) }
    let (url, identifier) = try executable(in: directory)
    let verifier = DigestWorkerExecutableVerifier()
    for mode: mode_t in [0o775, 0o757, 0o644, 0o655] {
        #expect(chmod(url.path, mode) == 0)
        #expect(throws: RuntimeProcessError.codeIdentity("unsafe executable"), "mode \(String(mode, radix: 8))") {
            try verifier.verify(executable: url, identifier: identifier)
        }
    }
    #expect(chmod(url.path, 0o755) == 0)

    // A symlink to it: O_NOFOLLOW refuses the link itself.
    let link = directory.appendingPathComponent("link")
    #expect(symlink(url.path, link.path) == 0)
    #expect(throws: RuntimeProcessError.codeIdentity("open errno \(ELOOP)")) {
        try verifier.verify(executable: link, identifier: identifier)
    }
    // A symlink earlier in the path.
    let linkedDirectory = directory.appendingPathComponent("linked-dir")
    #expect(symlink(directory.path, linkedDirectory.path) == 0)
    #expect(throws: RuntimeProcessError.codeIdentity("unsafe executable")) {
        try verifier.verify(executable: linkedDirectory.appendingPathComponent("koala-manager"), identifier: identifier)
    }
    // A directory, and a missing file.
    #expect(throws: RuntimeProcessError.codeIdentity("unsafe executable")) {
        try verifier.verify(executable: directory, identifier: identifier)
    }
    #expect(throws: RuntimeProcessError.codeIdentity("open errno \(ENOENT)")) {
        try verifier.verify(executable: directory.appendingPathComponent("missing"), identifier: identifier)
    }
}

/// Another user's executable is refused even with its right digest.
@Test(.enabled(if: geteuid() != 0, "root owns /bin/true"))
func anotherUsersExecutableIsRefused() throws {
    let url = URL(fileURLWithPath: "/usr/bin/true")
    let identifier = digest(try Data(contentsOf: url))
    #expect(throws: RuntimeProcessError.codeIdentity("unsafe executable")) {
        try DigestWorkerExecutableVerifier().verify(executable: url, identifier: identifier)
    }
}
#endif
