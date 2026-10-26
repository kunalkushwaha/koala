import Crypto
import KoalaSystem
import Foundation
import KoalaCore
import Testing
@testable import KoalaTransfer
@testable import KoalaTransferHost

/// The helper built from the audited source for this test process.
private enum Helper {
    static let url: URL = {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Experiments/F08/Guest/koala-transfer.c")
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-transfer-\(getpid())-\(UUID().uuidString.prefix(8))")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        process.arguments = ["-O2", "-Wall", "-Wextra", "-Werror", "-o", output.path, source.path]
        try! process.run(); process.waitUntilExit()
        precondition(process.terminationStatus == 0, "helper build failed")
        return output
    }()
}

private let limits = FileTransferLimits(maxEntries: 100, maxTotalBytes: 1 << 24, maxEntryBytes: 1 << 24)

private struct Area {
    let root: URL
    init() throws {
        // A /tmp path exercises canonicalization of a user-chosen symlink.
        root = URL(fileURLWithPath: "/tmp/kshx-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("outside"),
                                                withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: root.appendingPathComponent("outside/keep"))
    }
    var transfer: SafeHostTransfer {
        SafeHostTransfer(helper: Helper.url, stateDirectory: root.appendingPathComponent("state"))
    }
    func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    func remove() {
        _ = try? Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["-R", "u+w", root.path])
            .waitUntilExit()
        try? FileManager.default.removeItem(at: root)
    }
}

/// A no-follow description of a tree: path → kind, mode and content digest.
private func describe(_ path: String) -> [String: String]? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    var result: [String: String] = [:]
    let enumerator = FileManager.default.enumerator(atPath: path)
    while let item = enumerator?.nextObject() as? String {
        let full = path + "/" + item
        guard lstat(full, &info) == 0 else { continue }
        let mode = String(info.st_mode & 0o777, radix: 8)
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            result[item] = "link:" + ((try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "?")
        case S_IFDIR: result[item] = "dir:" + mode
        default:
            let data = FileManager.default.contents(atPath: full) ?? Data()
            result[item] = "file:\(mode):" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
    return result
}

private func makeSource(_ area: Area) throws -> String {
    let source = area.path("source")
    try FileManager.default.createDirectory(atPath: source + "/d/e", withIntermediateDirectories: true)
    try Data((0..<300_000).map { UInt8($0 % 241) }).write(to: URL(fileURLWithPath: source + "/d/big.bin"))
    try Data().write(to: URL(fileURLWithPath: source + "/empty"))
    try Data("x".utf8).write(to: URL(fileURLWithPath: source + "/d/e/x"))
    try FileManager.default.createSymbolicLink(atPath: source + "/d/link", withDestinationPath: "big.bin")
    chmod(source + "/d/big.bin", 0o640)
    chmod(source + "/d/e", 0o555)
    return source
}

private func copy(_ area: Area, from source: String, to destination: String,
                  replacement: FileTransferReplacement = .failIfExists) async throws -> (String?, String?) {
    var sent: String?
    var acked: String?
    let sink = try area.transfer.receive(into: destination, replacement: replacement, limits: limits,
                                         transferID: UUID().uuidString.lowercased())
    for try await frame in try area.transfer.send(from: source, limits: limits,
                                                  transferID: UUID().uuidString.lowercased()) {
        if case .manifest(let digest, _, _) = frame { sent = digest }
        if case .manifestAck(let digest) = try await sink.accept(frame) { acked = digest }
    }
    return (sent, acked)
}

@Test func hostTreesRoundTripThroughTheHelperExactly() async throws {
    let area = try Area(); defer { area.remove() }
    let source = try makeSource(area)
    let (sent, acked) = try await copy(area, from: source, to: area.path("copy"))
    #expect(sent != nil && sent == acked)
    #expect(describe(area.path("copy")) == describe(source))
    // The destination resolved through /tmp to its canonical parent (L01C2: the
    // area's real path; macOS's /tmp is /private/tmp, Linux's is /tmp).
    let resolved = try #require(realpath(area.root.path, nil))
    let canonicalRoot = String(cString: resolved)
    free(resolved)
    #expect(try SafeHostTransfer.canonicalDestination(area.path("copy")).hasPrefix(canonicalRoot + "/"))
}

@Test func replacementPoliciesAndSymlinkedDestinations() async throws {
    let area = try Area(); defer { area.remove() }
    let source = try makeSource(area)
    try FileManager.default.createDirectory(atPath: area.path("existing"), withIntermediateDirectories: false)
    try Data("old".utf8).write(to: URL(fileURLWithPath: area.path("existing/old")))
    let before = describe(area.path("existing"))
    await #expect(throws: SafeHostTransferError.refused("TRANSFER_EXISTS")) {
        _ = try await copy(area, from: source, to: area.path("existing"))
    }
    #expect(describe(area.path("existing")) == before)
    _ = try await copy(area, from: source, to: area.path("existing"), replacement: .replace)
    #expect(describe(area.path("existing")) == describe(source))

    // A destination that is a symlink is replaced as a link, never followed.
    let outsideBefore = describe(area.path("outside"))
    try FileManager.default.createSymbolicLink(atPath: area.path("linked"), withDestinationPath: area.path("outside"))
    _ = try await copy(area, from: source, to: area.path("linked"), replacement: .replace)
    #expect(describe(area.path("linked")) == describe(source))
    #expect(describe(area.path("outside")) == outsideBefore)
    #expect(try FileManager.default.contentsOfDirectory(atPath: area.root.path)
        .filter { $0.hasPrefix(".koala-transfer-") }.isEmpty)
}

@Test func hostileSourcesAreRefusedBeforeStreaming() async throws {
    let cases: [(String, (String, Area) throws -> Void, String)] = [
        ("fifo", { source, _ in mkfifo(source + "/pipe", 0o600) }, "TRANSFER_INVALID_ENTRY"),
        ("hardlink", { source, _ in
            try Data("a".utf8).write(to: URL(fileURLWithPath: source + "/a"))
            link(source + "/a", source + "/b")
        }, "TRANSFER_INVALID_ENTRY"),
        ("escaping link", { source, _ in
            try FileManager.default.createSymbolicLink(atPath: source + "/out", withDestinationPath: "../outside")
        }, "TRANSFER_INVALID_ENTRY"),
        ("absolute link", { source, area in
            try FileManager.default.createSymbolicLink(atPath: source + "/abs", withDestinationPath: area.path("outside"))
        }, "TRANSFER_INVALID_ENTRY"),
        ("control name", { source, _ in
            try Data().write(to: URL(fileURLWithPath: source + "/bad\nname"))
        }, "TRANSFER_INVALID_PATH"),
    ]
    for (label, prepare, code) in cases {
        let area = try Area(); defer { area.remove() }
        let source = area.path("source")
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: false)
        try prepare(source, area)
        var error: SafeHostTransferError?
        var manifest = false
        do {
            for try await frame in try area.transfer.send(from: source, limits: limits,
                                                          transferID: UUID().uuidString.lowercased()) {
                if case .manifest = frame { manifest = true }
            }
        } catch let caught as SafeHostTransferError { error = caught }
        #expect(error == .refused(code) && !manifest, "\(label): \(String(describing: error))")
    }
}

@Test func hostileFramesAndCancelLeaveTheHostUntouched() async throws {
    let area = try Area(); defer { area.remove() }
    let outsideBefore = describe(area.path("outside"))
    let traversal = try area.transfer.receive(into: area.path("dest"), replacement: .failIfExists,
                                              limits: limits, transferID: UUID().uuidString.lowercased())
    await #expect(throws: SafeHostTransferError.refused("TRANSFER_INVALID_PATH")) {
        _ = try await traversal.accept(.entry(TransferEntry(path: "../outside/evil", type: .directory, mode: 0o755)))
    }
    #expect(describe(area.path("dest")) == nil && describe(area.path("outside")) == outsideBefore)

    // Substituted content is refused at its last byte.
    let bytes = Data("hello".utf8)
    let digest = "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    let substitution = try area.transfer.receive(into: area.path("dest"), replacement: .failIfExists,
                                                 limits: limits, transferID: UUID().uuidString.lowercased())
    _ = try await substitution.accept(.entry(TransferEntry(path: "f", type: .regular, mode: 0o644,
                                                           size: 5, sha256: digest)))
    await #expect(throws: SafeHostTransferError.refused("TRANSFER_CHECKSUM")) {
        _ = try await substitution.accept(.content(transferOffset: 0, entryOffset: 0, bytes: Data("jello".utf8)))
    }
    #expect(describe(area.path("dest")) == nil)

    // Cancel mid-stream keeps an existing destination and removes staging.
    try FileManager.default.createDirectory(atPath: area.path("kept"), withIntermediateDirectories: false)
    try Data("old".utf8).write(to: URL(fileURLWithPath: area.path("kept/old")))
    let kept = describe(area.path("kept"))
    let cancelled = try area.transfer.receive(into: area.path("kept"), replacement: .replace,
                                              limits: limits, transferID: UUID().uuidString.lowercased())
    _ = try await cancelled.accept(.entry(TransferEntry(path: "new", type: .directory, mode: 0o755)))
    await cancelled.cancel()
    #expect(describe(area.path("kept")) == kept)
    #expect(try FileManager.default.contentsOfDirectory(atPath: area.root.path)
        .filter { $0.hasPrefix(".koala-transfer-") }.isEmpty)
}

@Test func aKilledHelperLeavesOnlyTheExistingDestination() async throws {
    let area = try Area(); defer { area.remove() }
    try FileManager.default.createDirectory(atPath: area.path("kept"), withIntermediateDirectories: false)
    try Data("old".utf8).write(to: URL(fileURLWithPath: area.path("kept/old")))
    let kept = describe(area.path("kept"))
    let id = UUID().uuidString.lowercased()
    let sink = try area.transfer.receive(into: area.path("kept"), replacement: .replace,
                                         limits: limits, transferID: id)
    _ = try await sink.accept(.entry(TransferEntry(path: "new", type: .directory, mode: 0o755)))
    // The staging tree exists while the helper is alive.
    #expect(FileManager.default.fileExists(atPath: area.path(".koala-transfer-\(id)/new")))
    kill(sink.helperPID, SIGKILL)
    await #expect(throws: SafeHostTransferError.self) {
        _ = try await sink.accept(.entry(TransferEntry(path: "more", type: .directory, mode: 0o755)))
    }
    #expect(describe(area.path("kept")) == kept)
    #expect(!FileManager.default.fileExists(atPath: area.path(".koala-transfer-\(id)")))

    // A CLI that itself died recovers with `abort`; the destination is never touched.
    let orphan = UUID().uuidString.lowercased()
    try FileManager.default.createDirectory(atPath: area.path(".koala-transfer-\(orphan)/a/b"),
                                            withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: area.path(".koala-transfer-\(orphan)/a/out"),
                                               withDestinationPath: area.path("outside"))
    let outside = describe(area.path("outside"))
    try area.transfer.abort(destination: area.path("kept"), transferID: orphan)
    try area.transfer.abort(destination: area.path("kept"), transferID: orphan)
    #expect(!FileManager.default.fileExists(atPath: area.path(".koala-transfer-\(orphan)")))
    #expect(describe(area.path("kept")) == kept && describe(area.path("outside")) == outside)
}

@Test func destinationsMustBeSelectableNames() {
    for bad in ["relative/x", "/", "/tmp/.", "/tmp/..", "/tmp/a\nb"] {
        #expect(throws: SafeHostTransferError.self, "\(bad)") {
            _ = try SafeHostTransfer.canonicalDestination(bad)
        }
    }
    #expect(throws: SafeHostTransferError.self) {
        _ = try SafeHostTransfer.canonicalDestination("/definitely-missing-parent/x")
    }
}

// W04C: single files round-trip through the helper with mode and bytes.
@Test func hostFilesRoundTripThroughTheHelperAsFileRoots() async throws {
    let area = try Area(); defer { area.remove() }
    let source = area.path("file.bin")
    try Data((0..<150_000).map { UInt8($0 % 233) }).write(to: URL(fileURLWithPath: source))
    chmod(source, 0o640)
    let (sent, acked) = try await copy(area, from: source, to: area.path("copy.bin"))
    #expect(sent != nil && sent == acked)
    var info = stat()
    #expect(lstat(area.path("copy.bin"), &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_mode & 0o777 == 0o640)
    #expect(FileManager.default.contents(atPath: area.path("copy.bin")) == FileManager.default.contents(atPath: source))
    // An existing file is kept without replace and swapped with it; no staging remains.
    try Data("other".utf8).write(to: URL(fileURLWithPath: area.path("other.txt")))
    await #expect(throws: SafeHostTransferError.self) {
        _ = try await copy(area, from: area.path("other.txt"), to: area.path("copy.bin"))
    }
    #expect(FileManager.default.contents(atPath: area.path("copy.bin")) == FileManager.default.contents(atPath: source))
    _ = try await copy(area, from: area.path("other.txt"), to: area.path("copy.bin"), replacement: .replace)
    #expect(FileManager.default.contents(atPath: area.path("copy.bin")) == Data("other".utf8))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: area.root.path).filter { $0.hasPrefix(".koala-transfer-") }
    #expect(leftovers.isEmpty)
}

// MARK: S04A2B2: a helper that dies at its own points

/// The helper built with `-DKOALA_TRANSFER_FAULTS`, and a wrapper per point
/// that arms it for that run only (the test process's environment is shared).
private enum FaultHelper {
    static let url: URL = {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Experiments/F08/Guest/koala-transfer.c")
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-transfer-faults-\(getpid())-\(UUID().uuidString.prefix(8))")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        process.arguments = ["-O2", "-DKOALA_TRANSFER_FAULTS", "-o", output.path, source.path]
        try! process.run(); process.waitUntilExit()
        precondition(process.terminationStatus == 0, "fault helper build failed")
        return output
    }()

    static func killed(at point: String, in area: Area) throws -> SafeHostTransfer {
        let wrapper = area.root.appendingPathComponent("helper-\(point)")
        try Data("#!/bin/sh\nKOALA_TRANSFER_FAULT=\(point) exec '\(url.path)' \"$@\"\n".utf8).write(to: wrapper)
        chmod(wrapper.path, 0o700)
        return SafeHostTransfer(helper: wrapper, stateDirectory: area.root.appendingPathComponent("state"))
    }
}

/// Sends SOURCE through a healthy helper into SINK; the last reply.
private func deliver(_ area: Area, _ source: String, into sink: HostTransferSink) async throws -> TransferFrame? {
    var last: TransferFrame?
    for try await frame in try area.transfer.send(from: source, limits: limits,
                                                  transferID: UUID().uuidString.lowercased()) {
        last = try await sink.accept(frame)
    }
    return last
}

private func stateFiles(_ area: Area) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: area.path("state"))) ?? []).sorted()
}

private func stagingTrees(_ area: Area) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: area.root.path)) ?? [])
        .filter { $0.hasPrefix(".koala-transfer-") }
}

@Test func aSendHelperThatDiesBetweenFramesFailsTheStream() async throws {
    let area = try Area(); defer { area.remove() }
    let source = try makeSource(area)
    let dying = try FaultHelper.killed(at: "send-hashed", in: area)
    var frames = 0
    await #expect(throws: SafeHostTransferError.helperFailed("signal 9")) {
        for try await _ in try dying.send(from: source, limits: limits,
                                          transferID: UUID().uuidString.lowercased()) { frames += 1 }
    }
    #expect(frames > 0)  // it died after some frames, at a frame boundary
}

@Test func aReceiveHelperThatDiesAfterPublishingCompletesTheCopy() async throws {
    for replacing in [false, true] {
        let area = try Area(); defer { area.remove() }
        let source = try makeSource(area)
        if replacing {
            try FileManager.default.createDirectory(atPath: area.path("dest"), withIntermediateDirectories: false)
            try Data("old".utf8).write(to: URL(fileURLWithPath: area.path("dest/old")))
        }
        for point in ["after-publish", "after-record"] {
            let id = UUID().uuidString.lowercased()
            let destination = area.path("dest-\(point)")
            if replacing { try FileManager.default.copyItem(atPath: area.path("dest"), toPath: destination) }
            let sink = try FaultHelper.killed(at: point, in: area).receive(
                into: destination, replacement: replacing ? .replace : .failIfExists, limits: limits, transferID: id)
            let reply = try await deliver(area, source, into: sink)
            guard case .manifestAck(let digest)? = reply else {
                Issue.record("\(point): \(String(describing: reply))"); continue
            }
            #expect(sink.completedByRecovery, "\(point)")
            #expect(digest.hasPrefix("sha256:") && describe(destination) == describe(source), "\(point)")
            #expect(stagingTrees(area).isEmpty, "\(point): \(stagingTrees(area))")
            #expect(stateFiles(area) == ["\(id).committed"], "\(point): \(stateFiles(area))")
            area.transfer.forget(transferID: id)
            #expect(stateFiles(area).isEmpty)
        }
    }
}

@Test func aReceiveHelperThatDiesBeforePublishingLeavesTheDestination() async throws {
    let area = try Area(); defer { area.remove() }
    let source = try makeSource(area)
    try FileManager.default.createDirectory(atPath: area.path("kept"), withIntermediateDirectories: false)
    try Data("old".utf8).write(to: URL(fileURLWithPath: area.path("kept/old")))
    let kept = describe(area.path("kept"))
    for point in ["entry-created", "content-written", "after-prepare"] {
        for (name, replacement) in [("fresh", FileTransferReplacement.failIfExists), ("kept", .replace)] {
            let id = UUID().uuidString.lowercased()
            let sink = try FaultHelper.killed(at: point, in: area).receive(
                into: area.path(name), replacement: replacement, limits: limits, transferID: id)
            await #expect(throws: SafeHostTransferError.helperFailed("signal 9"), "\(point) \(name)") {
                _ = try await deliver(area, source, into: sink)
            }
            #expect(!sink.completedByRecovery)
            #expect(!FileManager.default.fileExists(atPath: area.path("fresh")), "\(point)")
            #expect(describe(area.path("kept")) == kept, "\(point)")
            #expect(stagingTrees(area).isEmpty && stateFiles(area).isEmpty,
                    "\(point) \(name): \(stagingTrees(area)) \(stateFiles(area))")
        }
    }
}

@Test func oldCommitRecordsAreSweptAndOthersKept() throws {
    let area = try Area(); defer { area.remove() }
    let state = area.path("state")
    try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
    let (old, fresh) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
    for name in ["\(old).committed", "\(fresh).committed", "\(old).prepared", "notes.committed"] {
        try Data("v1\n".utf8).write(to: URL(fileURLWithPath: state + "/" + name))
    }
    let twoDaysAgo = Date().addingTimeInterval(-2 * 86_400)
    for name in ["\(old).committed", "\(old).prepared", "notes.committed"] {
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: state + "/" + name)
    }
    #expect(area.transfer.sweepCommitted() == 1)
    #expect(stateFiles(area) == ["\(fresh).committed", "\(old).prepared", "notes.committed"].sorted())
}

/// L10F: frames as a guest's sender would send them, straight to the receiving helper.
private func receive(_ area: Area, _ entries: [TransferEntry], contents: [String: Data] = [:],
                     into destination: String) async throws {
    let sink = try area.transfer.receive(into: destination, replacement: .failIfExists, limits: limits,
                                         transferID: UUID().uuidString.lowercased())
    var offset: Int64 = 0
    for entry in entries {
        _ = try await sink.accept(.entry(entry))
        if let data = contents[entry.path], !data.isEmpty {
            _ = try await sink.accept(.content(transferOffset: offset, entryOffset: 0, bytes: data))
            offset += Int64(data.count)
        }
    }
    _ = try await sink.accept(.manifest(digest: TransferManifest.digest(entries), entries: Int64(entries.count),
                                        bytes: offset))
}

// L10F: each link's target stays inside the tree on its own, but together
// `up -> ../../..` and `k -> up/../keep` name a file beside the destination.
// The helper refuses a target that passes through another link of the
// transfer, and publishes nothing.
@Test func aLinkThroughAnotherLinkIsRefused() async throws {
    let area = try Area(); defer { area.remove() }
    let tree = [
        TransferEntry(path: "a", type: .directory, mode: 0o755),
        TransferEntry(path: "a/b", type: .directory, mode: 0o755),
        TransferEntry(path: "a/b/c", type: .directory, mode: 0o755),
        TransferEntry(path: "a/b/c/up", type: .symlink, mode: 0o777, target: "../../.."),
    ]
    let crossing = tree + [TransferEntry(path: "a/b/c/k", type: .symlink, mode: 0o777, target: "up/../outside/keep")]
    await #expect(throws: (any Error).self) {
        try await receive(area, crossing, into: area.path("copy"))
    }
    #expect(describe(area.path("copy")) == nil, "nothing is published")
    // A link to another link (ending there) is still accepted, as is each one alone.
    let ending = tree + [TransferEntry(path: "a/b/c/k", type: .symlink, mode: 0o777, target: "up")]
    try await receive(area, ending, into: area.path("copy2"))
    #expect(describe(area.path("copy2"))?["a/b/c/k"] == "link:up")
}

// L10F: what a sender asks for, group and other write are never granted.
@Test func receivedModesAreNeverGroupOrOtherWritable() async throws {
    let area = try Area(); defer { area.remove() }
    let data = Data("shared".utf8)
    let digest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try await receive(area, [
        TransferEntry(path: "d", type: .directory, mode: 0o777),
        TransferEntry(path: "d/f", type: .regular, mode: 0o666, size: Int64(data.count), sha256: digest),
    ], contents: ["d/f": data], into: area.path("copy"))
    let tree = describe(area.path("copy"))
    #expect(tree?["d"] == "dir:755")
    #expect(tree?["d/f"]?.hasPrefix("file:644:") == true, "\(String(describing: tree))")
}
