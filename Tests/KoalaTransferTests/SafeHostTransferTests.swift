import CryptoKit
import Darwin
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
    // The destination resolved through /tmp to its canonical parent.
    #expect(try SafeHostTransfer.canonicalDestination(area.path("copy")).hasPrefix("/private/tmp/"))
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
