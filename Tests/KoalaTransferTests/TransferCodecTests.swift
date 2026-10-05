import CryptoKit
import Foundation
import Testing
@testable import KoalaTransfer
@testable import KoalaTransferHost

func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func regular(_ path: String, _ bytes: Data, mode: Int = 0o644) -> TransferEntry {
    TransferEntry(path: path, type: .regular, mode: mode, size: Int64(bytes.count),
                  sha256: digest(bytes))
}

@Test func pathRulesRejectTraversalAliasesAndMalformedComponents() throws {
    for bad in ["", "/abs", "a/", "a//b", ".", "..", "a/./b", "a/../b", "a\\b",
                "a\u{0}b", "a\tb", "a\nb", "a\u{1}b", "a\u{7F}b",
                String(repeating: "x", count: 256),
                String(repeating: "a/", count: 2049) + "a"] {
        #expect(throws: TransferError.self, "\(bad.prefix(20))") {
            _ = try TransferPath.components(bad)
        }
    }
    #expect(try TransferPath.components("dir/sub/file.txt") == ["dir", "sub", "file.txt"])
    #expect(try TransferPath.components("名前/ファイル") == ["名前", "ファイル"])
    // Case and Unicode-normalization aliases collide.
    #expect(TransferPath.collisionKey("Dir/File") == TransferPath.collisionKey("dir/file"))
    #expect(TransferPath.collisionKey("caf\u{E9}") == TransferPath.collisionKey("cafe\u{301}"))
}

@Test func symlinkTargetsMustStayInsideTheRoot() throws {
    try TransferPath.validateLinkTarget("sibling", linkPath: "link")
    try TransferPath.validateLinkTarget("../top", linkPath: "dir/link")
    try TransferPath.validateLinkTarget("./x/../y", linkPath: "dir/link")
    for (target, link) in [("../escape", "link"), ("../../x", "a/link"), ("/etc/passwd", "link"),
                           ("a/../../x", "link"), ("", "link"), ("a\\b", "link"),
                           ("a\nb", "link"), ("a\tb", "link")] {
        #expect(throws: TransferError.self, "\(target)") {
            try TransferPath.validateLinkTarget(target, linkPath: link)
        }
    }
}

@Test func entriesRejectSpecialBitsAndInconsistentFields() {
    let ok = regular("f", Data("x".utf8))
    #expect((try? ok.validate(maxEntryBytes: 10)) != nil)
    let cases: [TransferEntry] = [
        TransferEntry(path: "f", type: .regular, mode: 0o4755, size: 1, sha256: ok.sha256),
        TransferEntry(path: "d", type: .directory, mode: 0o1777),
        TransferEntry(path: "f", type: .regular, mode: 0o644, size: 11, sha256: ok.sha256),
        TransferEntry(path: "f", type: .regular, mode: 0o644, size: -1, sha256: ok.sha256),
        TransferEntry(path: "f", type: .regular, mode: 0o644, size: 1, sha256: "md5:abc"),
        TransferEntry(path: "f", type: .regular, mode: 0o644, size: 1),
        TransferEntry(path: "d", type: .directory, mode: 0o755, size: 0),
        TransferEntry(path: "l", type: .symlink, mode: 0o777, target: "../out"),
        TransferEntry(path: "l", type: .symlink, mode: 0o755, target: "in"),
    ]
    for entry in cases {
        #expect(throws: TransferError.self, "\(entry)") { try entry.validate(maxEntryBytes: 10) }
    }
}

@Test func metadataFramesAreStrict() throws {
    let entry = TransferFrame.entry(regular("a/b", Data("hi".utf8)))
    let encoded = try #require(try entry.encodedMetadata())
    #expect(try TransferFrame.decodeMetadata(encoded) == entry)
    for frame in [TransferFrame.manifest(digest: "sha256:x", entries: 2, bytes: 3),
                  .ack(bytes: 5, entries: 1), .manifestAck(digest: "d"), .query,
                  .error(code: "X")] {
        #expect(try TransferFrame.decodeMetadata(try #require(try frame.encodedMetadata())) == frame)
    }
    let bad = [
        #"{"kind":"ack","bytes":1,"entries":1,"extra":0}"#,
        #"{"kind":"ack","bytes":1.5,"entries":1}"#,
        #"{"kind":"ack","bytes":true,"entries":1}"#,
        #"{"kind":"ack","bytes":-1,"entries":1}"#,
        #"{"kind":"hardlink"}"#,
        #"{"kind":"entry","entry":{"path":"p","type":"fifo","mode":420}}"#,
        #"{"kind":"entry","entry":{"path":"p","type":"directory","mode":493,"size":0}}"#,
        #"{"kind":"entry","entry":{"path":"p","type":"regular","mode":420,"size":1.5,"sha256":"x"}}"#,
        #"[1,2]"#, "not json",
    ]
    for text in bad {
        #expect(throws: TransferError.self, "\(text)") {
            _ = try TransferFrame.decodeMetadata(Data(text.utf8))
        }
    }
}

@Test func contentFramesCarryExactOffsetsAndBoundedPayloads() throws {
    let frame = TransferFrame.content(transferOffset: 70_000, entryOffset: 5, bytes: Data([1, 2, 3]))
    let data = try #require(frame.encodedContent())
    #expect(data.count == 19)
    #expect(try TransferFrame.decodeContent(data) == frame)
    #expect(throws: TransferError.self) { _ = try TransferFrame.decodeContent(Data(count: 16)) }
    #expect(throws: TransferError.self) {
        _ = try TransferFrame.decodeContent(Data(count: 16 + 65_537))
    }
    var huge = Data(repeating: 0xff, count: 16); huge.append(1)
    #expect(throws: TransferError.self) { _ = try TransferFrame.decodeContent(huge) }
}

@Test func decodersNeverCrashOnRandomInput() {
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<2_000 {
        let length = Int.random(in: 0...96, using: &generator)
        let data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
        for decode in [TransferFrame.decodeMetadata, TransferFrame.decodeContent] {
            do { _ = try decode(data) } catch is TransferError {} catch {
                Issue.record("unexpected error \(error)")
            }
        }
    }
}

private func tree() -> (frames: [TransferFrame], entries: [TransferEntry]) {
    let a = Data(repeating: 0x41, count: 100_000)
    let b = Data("small".utf8)
    let entries = [
        TransferEntry(path: "dir", type: .directory, mode: 0o755),
        regular("dir/a.bin", a),
        TransferEntry(path: "dir/link", type: .symlink, mode: 0o777, target: "a.bin"),
        regular("b.txt", b, mode: 0o600),
        regular("empty", Data()),
    ]
    var frames: [TransferFrame] = []
    var offset: Int64 = 0
    for (entry, content) in zip(entries, [nil, a, nil, b, Data()]) {
        frames.append(.entry(entry))
        guard let content, !content.isEmpty else { continue }
        var entryOffset = 0
        while entryOffset < content.count {
            let chunk = content[entryOffset..<min(entryOffset + 65_536, content.count)]
            frames.append(.content(transferOffset: offset, entryOffset: Int64(entryOffset),
                                   bytes: Data(chunk)))
            offset += Int64(chunk.count); entryOffset += chunk.count
        }
    }
    frames.append(.manifest(digest: TransferManifest.digest(entries),
                            entries: Int64(entries.count), bytes: offset))
    return (frames, entries)
}

@Test func receiverAcceptsAValidTreeAndBindsTheManifest() throws {
    let (frames, entries) = tree()
    var receiver = TransferReceiver(maxEntries: 10, maxTotalBytes: 1 << 20, maxEntryBytes: 1 << 20)
    for frame in frames { try receiver.accept(frame) }
    #expect(receiver.manifestDigest == TransferManifest.digest(entries))
    #expect(throws: TransferError.self) { try receiver.accept(.query) }
}

@Test func receiverRejectsEveryOrderingTruncationSubstitutionAndBudgetViolation() {
    let (frames, _) = tree()
    func run(_ mutate: (inout [TransferFrame]) -> Void,
             limits: (Int64, Int64, Int64) = (10, 1 << 20, 1 << 20)) -> TransferError? {
        var copy = frames; mutate(&copy)
        var receiver = TransferReceiver(maxEntries: limits.0, maxTotalBytes: limits.1,
                                        maxEntryBytes: limits.2)
        do { for frame in copy { try receiver.accept(frame) }; return nil }
        catch let error as TransferError { return error } catch { return nil }
    }
    // Skipped, repeated and reordered content.
    #expect(run { $0.remove(at: 2) }?.code == "TRANSFER_OFFSET")
    #expect(run { $0.insert($0[2], at: 3) }?.code == "TRANSFER_OFFSET")
    #expect(run { $0.swapAt(2, 3) }?.code == "TRANSFER_OFFSET")
    // Substituted content with a valid length.
    #expect(run {
        if case .content(let t, let e, let bytes) = $0[3] {
            var changed = bytes; changed[0] ^= 0xff
            $0[3] = .content(transferOffset: t, entryOffset: e, bytes: changed)
        }
    }?.code == "TRANSFER_CHECKSUM")
    // Truncation: manifest while a file is open; duplicate and colliding paths.
    #expect(run { $0.removeSubrange(3..<4); $0.removeSubrange(3..<4) }?.code != nil)
    #expect(run { $0.insert(.entry(TransferEntry(path: "DIR", type: .directory, mode: 0o755)), at: 1) }?
        .code == "TRANSFER_INVALID_ENTRY")
    #expect(run { $0.insert(.entry(TransferEntry(path: "x/y", type: .directory, mode: 0o755)), at: 0) }?
        .code == "TRANSFER_INVALID_ENTRY")
    // Budgets.
    #expect(run({ _ in }, limits: (3, 1 << 20, 1 << 20))?.code == "TRANSFER_BUDGET")
    #expect(run({ _ in }, limits: (10, 50_000, 1 << 20))?.code != nil)
    #expect(run({ _ in }, limits: (10, 1 << 20, 10))?.code == "TRANSFER_INVALID_ENTRY")
    // Manifest must match exactly.
    #expect(run {
        $0[$0.count - 1] = .manifest(digest: "sha256:" + String(repeating: "0", count: 64),
                                     entries: 5, bytes: 100_005)
    }?.code == "TRANSFER_MANIFEST")
    #expect(run {
        if case .manifest(let d, let e, let b) = $0[$0.count - 1] {
            $0[$0.count - 1] = .manifest(digest: d, entries: e - 1, bytes: b)
        }
    }?.code == "TRANSFER_MANIFEST")
}

// W09A2B: the CLI's resume rule over a re-walked source.
@Test func resumeSkipsAcknowledgedEntriesAndTrimsAStraddlingFrame() {
    var filter = TransferResumeFilter(acknowledgedEntries: 2, acknowledgedBytes: 100)
    let a = TransferEntry(path: "a", type: .directory, mode: 0o755)
    let b = TransferEntry(path: "a/b", type: .regular, mode: 0o644, size: 160, sha256: "sha256:" + String(repeating: "0", count: 64))
    let c = TransferEntry(path: "a/c", type: .regular, mode: 0o644, size: 0, sha256: "sha256:" + String(repeating: "0", count: 64))
    #expect(filter.next(.entry(a)) == nil)
    #expect(filter.next(.entry(b)) == nil, "both acknowledged entries are skipped")
    #expect(filter.next(.content(transferOffset: 0, entryOffset: 0, bytes: Data(repeating: 1, count: 64))) == nil)
    let straddling = filter.next(.content(transferOffset: 64, entryOffset: 64, bytes: Data(0..<64)))
    #expect(straddling == .content(transferOffset: 100, entryOffset: 100, bytes: Data(36..<64)),
            "the frame across the acknowledged byte is trimmed to start exactly there")
    let after = TransferFrame.content(transferOffset: 128, entryOffset: 128, bytes: Data(repeating: 2, count: 32))
    #expect(filter.next(after) == after)
    #expect(filter.next(.entry(c)) == .entry(c), "the first unacknowledged entry is sent")
    let manifest = TransferFrame.manifest(digest: "sha256:" + String(repeating: "1", count: 64), entries: 3, bytes: 160)
    #expect(filter.next(manifest) == manifest)
    var fresh = TransferResumeFilter(acknowledgedEntries: 0, acknowledgedBytes: 0)
    #expect(fresh.next(.entry(a)) == .entry(a), "a fresh stream sends everything")
}

// W04C: a single-file root is one regular entry with the empty path.
@Test func aFileRootIsTheFirstAndOnlyRegularEntry() throws {
    let data = Data((0..<70_000).map { UInt8($0 % 199) })
    let root = regular("", data, mode: 0o640)
    let frames: [TransferFrame] = [
        .entry(root),
        .content(transferOffset: 0, entryOffset: 0, bytes: data.prefix(65_536)),
        .content(transferOffset: 65_536, entryOffset: 65_536, bytes: data.dropFirst(65_536)),
        .manifest(digest: TransferManifest.digest([root]), entries: 1, bytes: Int64(data.count)),
    ]
    var receiver = TransferReceiver(maxEntries: 10, maxTotalBytes: 1 << 20, maxEntryBytes: 1 << 20)
    for frame in frames { try receiver.accept(frame) }
    #expect(receiver.manifestDigest == TransferManifest.digest([root]))
    #expect(root.manifestLine.hasPrefix("regular\t\t640\t70000\tsha256:"), "the agent's manifest line")
    func refused(_ frames: [TransferFrame]) -> Bool {
        var receiver = TransferReceiver(maxEntries: 10, maxTotalBytes: 1 << 20, maxEntryBytes: 1 << 20)
        do { for frame in frames { try receiver.accept(frame) }; return false } catch { return true }
    }
    let empty = regular("", Data())
    #expect(refused([.entry(empty), .entry(regular("x", Data()))]), "nothing follows a file root")
    #expect(refused([.entry(regular("x", Data())), .entry(empty)]), "a file root is first")
    #expect(refused([.entry(empty), .entry(empty)]), "one file root")
    #expect(refused([.entry(TransferEntry(path: "", type: .directory, mode: 0o755))]), "only a regular file")
    #expect(refused([.entry(TransferEntry(path: "", type: .symlink, mode: 0o777, target: "x"))]))
    #expect(throws: TransferError.self, "paths keep their rules") { _ = try TransferPath.components("") }
}
