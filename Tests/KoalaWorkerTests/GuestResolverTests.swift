// C15A: a lean VM's readiness check writes its resolver and hostname files
// only when they differ, so a VM whose disk is full still boots. The script runs here on
// real files, with the host's shell and tools standing in for busybox.
import Foundation
import Testing
@_spi(Testing) @testable import KoalaWorker

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c15a-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func ensure(_ file: URL, _ text: String = WorkerBackendChecks.leanResolver,
                    busybox: String = "") throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "set -e; B=\(busybox); " + WorkerBackendChecks.ensureFileFunction + "; koala_ensure \"$1\" \"$2\"",
                         "koala-ready", text, file.path]
    process.standardError = Pipe()
    try process.run(); process.waitUntilExit()
    return process.terminationStatus
}

private func identity(_ file: URL) throws -> (inode: UInt64, modified: Date) {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    return ((attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            attributes[.modificationDate] as? Date ?? .distantFuture)
}

private func text(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }

@Test func theResolverTextIsWhatConfigureDnsWroteBefore() {
    // VMs booted before C15A hold this text, so their next boot writes nothing.
    #expect(WorkerBackendChecks.leanResolver == "nameserver 192.168.127.1\noptions timeout:1 attempts:2\n")
}

@Test func theSameResolverTextIsLeftUntouched() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("resolv.conf")
    try Data(WorkerBackendChecks.leanResolver.utf8).write(to: file)
    let past = Date(timeIntervalSince1970: 946_684_800)
    try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
    let before = try identity(file)
    #expect(try ensure(file) == 0)
    let after = try identity(file)
    #expect(after.inode == before.inode)
    #expect(after.modified == past)
    #expect(try text(file) == WorkerBackendChecks.leanResolver)
}

@Test func otherResolverTextIsRewrittenInPlace() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    // Other text, the same text less its last newline, and longer text.
    let samples = ["nameserver 8.8.8.8\n", String(WorkerBackendChecks.leanResolver.dropLast()),
                   WorkerBackendChecks.leanResolver + "search example.test\n", ""]
    for (index, sample) in samples.enumerated() {
        let file = root.appendingPathComponent("resolv-\(index).conf")
        try Data(sample.utf8).write(to: file)
        let inode = try identity(file).inode
        #expect(try ensure(file) == 0, "sample \(index)")
        #expect(try identity(file).inode == inode, "sample \(index): the same file")
        #expect(try text(file) == WorkerBackendChecks.leanResolver, "sample \(index)")
    }
}

@Test func aMissingOrLinkedResolverBecomesARegularFile() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let missing = root.appendingPathComponent("missing.conf")
    #expect(try ensure(missing) == 0)
    #expect(try text(missing) == WorkerBackendChecks.leanResolver)
    #expect(try FileManager.default.attributesOfItem(atPath: missing.path)[.posixPermissions] as? Int == 0o644)

    // A symlink, as some images ship it: replaced, its target untouched.
    let target = root.appendingPathComponent("stub-resolv.conf")
    try Data("nameserver 127.0.0.53\n".utf8).write(to: target)
    for (name, destination) in [("linked.conf", target.path), ("dangling.conf", root.appendingPathComponent("none").path)] {
        let link = root.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
        #expect(try ensure(link) == 0, "\(name)")
        #expect(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeRegular,
                "\(name): no longer a link")
        #expect(try text(link) == WorkerBackendChecks.leanResolver, "\(name)")
        #expect(try FileManager.default.attributesOfItem(atPath: link.path)[.posixPermissions] as? Int == 0o644,
                "\(name): readable")
    }
    #expect(try text(target) == "nameserver 127.0.0.53\n")
}

@Test func aResolverPathThatIsADirectoryFailsTheCheck() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("resolv.conf")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    #expect(try ensure(directory) != 0)
}

@Test func theLeanGuestScriptSetsTheHostnameAndTheResolverOnlyWithANetwork() {
    let networked = WorkerBackendChecks.leanGuestFilesScript(resolver: true)
    #expect(networked.contains("koala_ensure \"$1\" /etc/resolv.conf;"))
    #expect(networked.hasSuffix("$B hostname \"$2\"; koala_ensure \"$2\" /etc/hostname || true"))
    #expect(!WorkerBackendChecks.leanGuestFilesScript(resolver: false).contains("resolv.conf"))
}

// C33: an image built FROM scratch has no /etc; the script makes it, then writes the
// resolver (run here with the guest's /etc under a scratch folder; hostname needs root).
@Test func aGuestWithoutEtcGetsOne() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let script = WorkerBackendChecks.leanGuestFilesScript(resolver: true)
    #expect(script.hasPrefix("$B mkdir -p /etc; "))
    let resolverPart = script.components(separatedBy: "$B hostname")[0]
        .replacingOccurrences(of: "/etc", with: root.path + "/etc")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "set -e; B=; " + resolverPart, "koala-ready", WorkerBackendChecks.leanResolver, "h"]
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(try text(root.appendingPathComponent("etc/resolv.conf")) == WorkerBackendChecks.leanResolver)
}

// C54 (#470): an image may ship its own resolver or hostname file readable only by
// root (curlimages/curl's resolv.conf is 0700), and every user's resolver reads it.
@Test func anImagesRootOnlyFileBecomesReadableWhateverItHolds() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    func mode(_ file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    }
    // Other text: rewritten in place, and readable.
    let other = root.appendingPathComponent("other.conf")
    try Data().write(to: other)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: other.path)
    let inode = try identity(other).inode
    #expect(try ensure(other) == 0)
    #expect(try identity(other).inode == inode)
    #expect(try text(other) == WorkerBackendChecks.leanResolver)
    #expect(try mode(other) == 0o644)

    // The text already there (a VM booted before C54): no write, but readable.
    let same = root.appendingPathComponent("same.conf")
    try Data(WorkerBackendChecks.leanResolver.utf8).write(to: same)
    let past = Date(timeIntervalSince1970: 946_684_800)
    try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: past],
                                          ofItemAtPath: same.path)
    let before = try identity(same)
    #expect(try ensure(same) == 0)
    #expect(try identity(same).inode == before.inode)
    #expect(try identity(same).modified == past)
    #expect(try mode(same) == 0o644)
}

// C54: a file already 0644 gets no chmod (on the overlay root, a chmod of a file still in
// the image's layer would copy it up, which a full disk can't take), and a directory at
// the path (only /etc/hostname's call goes on past a failed write) keeps its mode.
@Test func aFileAlreadyReadableGetsNoChmodAndADirectoryKeepsItsMode() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    // `$B` is a wrapper that logs each command it runs, then runs it.
    let log = root.appendingPathComponent("commands.log")
    let wrapper = root.appendingPathComponent("busybox")
    try Data("#!/bin/sh\necho \"$1\" >>'\(log.path)'\nexec \"$@\"\n".utf8).write(to: wrapper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    func chmods() throws -> Int {
        guard let logged = try? String(contentsOf: log, encoding: .utf8) else { return 0 }
        return logged.split(separator: "\n").filter { $0 == "chmod" }.count
    }
    let ready = root.appendingPathComponent("ready.conf")
    try Data(WorkerBackendChecks.leanResolver.utf8).write(to: ready)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ready.path)
    #expect(try ensure(ready, busybox: wrapper.path) == 0)
    #expect(try chmods() == 0)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ready.path)
    #expect(try ensure(ready, busybox: wrapper.path) == 0)
    #expect(try chmods() == 1)

    // A directory: the write fails, and as hostname's best-effort call (`|| true`)
    // goes on, the directory isn't made 0644.
    let directory = root.appendingPathComponent("hostname")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "set -e; B=; " + WorkerBackendChecks.ensureFileFunction +
                         "; koala_ensure h \"$1\" || true", "koala-ready", directory.path]
    process.standardError = Pipe()
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o755)
}
