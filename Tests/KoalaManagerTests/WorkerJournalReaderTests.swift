import Foundation
import KoalaSystem
@testable import KoalaManager
import KoalaWorker
import Testing

// S04A2A: an ended worker's journal is read to its last complete record.

@Test func anEndedWorkersJournalIsReadToItsLastCompleteRecord() throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("kj-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("events.jsonl")
    let journal = try WorkerJournal(url: url, runID: "run-ended", workerID: "worker-ended")
    for kind in ["starting", "ready", "execution-intent"] {
        _ = try journal.append(kind: kind, payload: [:], durable: true)
    }
    // The worker died in the middle of its next record.
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"schemaVersion":1,"runId":"run-ended","sequ"#.utf8))
    try handle.close()

    let reader = StrictWorkerJournalReader()
    let after = try reader.eventsAfterEnd(journal: url, runID: "run-ended", workerInstanceID: "worker-ended", after: 1)
    #expect(after.map(\.sequence) == [2, 3])
    #expect(after.map(\.type) == ["ready", "execution-intent"])
    #expect(try reader.eventsAfterEnd(journal: url, runID: "run-ended", workerInstanceID: "worker-ended", after: 3).isEmpty)
    // Another run's or worker's journal is refused, never applied.
    #expect(throws: ManagerError.self) {
        try reader.eventsAfterEnd(journal: url, runID: "run-ended", workerInstanceID: "worker-other", after: 0)
    }
    #expect(throws: ManagerError.self) {
        try reader.eventsAfterEnd(journal: url, runID: "run-other", workerInstanceID: "worker-ended", after: 0)
    }
}

/// L10C: opens `fifo` for writing once a reader has it open, for up to
/// `seconds`, then closes it: a reader blocked in open() (the defect) is
/// released, so the test ends either way.
func releaseBlockedReader(of fifo: String, after seconds: Double) {
    Thread.detachNewThread {
        let deadline = Date().addingTimeInterval(seconds + 2)
        Thread.sleep(forTimeInterval: seconds)
        while Date() < deadline {
            let writer = open(fifo, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer >= 0 { close(writer); return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}

// L10C: a FIFO in the journal's place (the worker can write its run
// directory) is refused at once; the manager's open does not block on it.
@Test func aFIFOInTheJournalsPlaceIsRefusedWithoutBlocking() throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("kj-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("events.jsonl")
    try #require(mkfifo(url.path, 0o600) == 0)
    releaseBlockedReader(of: url.path, after: 3)
    let started = Date()
    #expect(throws: ManagerError.self) {
        try StrictWorkerJournalReader().eventsAfterEnd(journal: url, runID: "run", workerInstanceID: "worker", after: 0)
    }
    #expect(Date().timeIntervalSince(started) < 2, "the open blocked until a writer came")
}

// MARK: C43 (#427): the manager frees the journal's space it has ingested

private func c43Journal(
    _ name: String, records: Int = 400, durable: Bool = false
) throws -> (root: URL, url: URL, journal: WorkerJournal) {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("kj-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let url = root.appendingPathComponent("events.jsonl")
    let journal = try WorkerJournal(url: url, runID: "run-\(name)", workerID: "worker-\(name)", limit: 1 << 20)
    // About 300 bytes a record: C43A's 400 records (about 120 KB) are past the
    // 64 KiB a release always keeps.
    for index in 0..<records {
        _ = try journal.append(
            kind: "execution-result", payload: ["note": String(repeating: "x", count: 160), "n": "\(index + 1)"],
            durable: durable)
    }
    return (root, url, journal)
}

private func c43Handle(_ name: String, _ url: URL) -> ManagedWorkerHandle {
    ManagedWorkerHandle(
        runID: "run-\(name)", workerInstanceID: "worker-\(name)", pid: 1,
        processStartIdentity: "1:1", controlSocket: url.deletingLastPathComponent().appendingPathComponent("c.sock"),
        journal: url, reconnectSecret: Data(repeating: 7, count: 32))
}

private func allocatedAndSize(_ url: URL) throws -> (allocated: Int64, size: Int64) {
    var info = stat()
    try #require(stat(url.path, &info) == 0)
    return (Int64(info.st_blocks) * 512, Int64(info.st_size))
}

@Test func ingestedRecordsAreReleasedAndTheRestAreStillRead() throws {
    let (root, url, journal) = try c43Journal("release")
    defer { try? FileManager.default.removeItem(at: root) }
    let handle = c43Handle("release", url)
    let reader = StrictWorkerJournalReader()
    #expect(try reader.events(from: handle, after: 0, through: 400).map(\.sequence) == Array(1...400))
    let before = try allocatedAndSize(url)

    try reader.release(from: handle, through: 300)
    let after = try allocatedAndSize(url)
    #expect(after.size == before.size, "the size is kept, so the worker's offsets don't move")
    #expect(after.allocated < before.allocated, "the blocks holding ingested records are freed")
    #expect(try reader.events(from: handle, after: 300, through: 400).map(\.sequence) == Array(301...400))
    #expect(try reader.eventsAfterEnd(
        journal: url, runID: "run-release", workerInstanceID: "worker-release", after: 300
    ).map(\.sequence) == Array(301...400))
    // Records after the ones ingested were never released.
    #expect(throws: ManagerError.self) { try reader.events(from: handle, after: 2, through: 400) }

    // Everything ingested: nothing to read, and the worker keeps appending.
    try reader.release(from: handle, through: 400)
    #expect(try reader.events(from: handle, after: 400, through: 400).isEmpty)
    _ = try journal.append(kind: "execution-intent", payload: [:], durable: false)
    _ = try journal.append(kind: "execution-started", payload: [:], durable: false)
    let more = try reader.events(from: handle, after: 400, through: 402)
    #expect(more.map(\.sequence) == [401, 402])
    #expect(more.map(\.type) == ["execution-intent", "execution-started"])
    #expect(try allocatedAndSize(url).allocated <= StrictWorkerJournalReader.releaseMargin + 8192,
            "only the last 64 KiB and the block they start in stay allocated")
}

@Test func maximumBytesBoundsWhatIsKeptNotTheFilesLength() throws {
    let (root, url, _) = try c43Journal("bound")
    defer { try? FileManager.default.removeItem(at: root) }
    let handle = c43Handle("bound", url)
    let small = StrictWorkerJournalReader(maximumBytes: 96 * 1024)
    #expect(throws: ManagerError.self) { try small.events(from: handle, after: 0, through: 400) }
    try StrictWorkerJournalReader().release(from: handle, through: 395)
    #expect(try small.events(from: handle, after: 395, through: 400).map(\.sequence) == Array(396...400))
}

// A compromised worker can replace its journal: nothing that isn't this run's
// own journal, with one name, is ever released.
@Test func aHardLinkOrAForeignFileIsNeverReleased() throws {
    let (root, url, _) = try c43Journal("link")
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = StrictWorkerJournalReader()
    let other = root.appendingPathComponent("users-file")
    try #require(link(url.path, other.path) == 0)
    let before = try allocatedAndSize(url)
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("link", url), through: 400) }
    #expect(try allocatedAndSize(url) == before)
    try FileManager.default.removeItem(at: other)

    // Another run's records: refused before anything is freed.
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("someone-else", url), through: 400) }
    #expect(try allocatedAndSize(url) == before)

    // Bytes that aren't records at all.
    let foreign = root.appendingPathComponent("foreign.jsonl")
    try Data(String(repeating: "not a journal record\n", count: 3000).utf8).write(to: foreign)
    try #require(chmod(foreign.path, 0o600) == 0)
    let foreignBefore = try allocatedAndSize(foreign)
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("link", foreign), through: 1) }
    #expect(try allocatedAndSize(foreign) == foreignBefore)
}

// MARK: C43A (#437): APFS refills holes punched near the tail

private func dataStart(_ url: URL) throws -> Int64 {
    let descriptor = open(url.path, O_RDONLY)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    // C43B: through KoalaSystem, since Glibc hides SEEK_DATA (_GNU_SOURCE).
    return firstData(descriptor) ?? -1
}

// C43B: SEEK_HOLE, which Glibc hides behind _GNU_SOURCE; its value differs
// between Linux (4) and Darwin.
#if canImport(Darwin)
private let seekHole = SEEK_HOLE
#else
private let seekHole: Int32 = 4
#endif

// What APFS does to a released range while the worker appends and fsyncs: it
// becomes allocated zeros, and SEEK_DATA points at them. Written here with
// zeros, so it happens on every file system.
@Test func zerosTheFileSystemRefilledAreSkippedAndReleasedAgain() throws {
    let (root, url, journal) = try c43Journal("refill")
    defer { try? FileManager.default.removeItem(at: root) }
    let handle = c43Handle("refill", url)
    let reader = StrictWorkerJournalReader()
    try reader.release(from: handle, through: 400)
    let kept = try dataStart(url)
    try #require(kept > 0)

    let descriptor = open(url.path, O_WRONLY)
    try #require(descriptor >= 0)
    let zeros = [UInt8](repeating: 0, count: Int(kept))
    try #require(pwrite(descriptor, zeros, zeros.count, 0) == zeros.count)
    close(descriptor)
    try #require(try dataStart(url) == 0, "the released range is data again, as on APFS")
    let refilled = try allocatedAndSize(url).allocated

    _ = try journal.append(kind: "execution-intent", payload: [:], durable: true)
    #expect(try reader.events(from: handle, after: 400, through: 401).map(\.sequence) == [401])
    try reader.release(from: handle, through: 401)
    #expect(try allocatedAndSize(url).allocated < refilled, "the refilled zeros are punched again")
    #expect(try reader.events(from: handle, after: 401, through: 401).isEmpty)
}

// The real pattern: the worker appends and fsyncs each record while the manager
// reads and releases. On APFS, C43's release (up to the tail) made most reads
// start at refilled zeros.
@Test func releasesWhileTheWorkerAppendsAndSyncsKeepTheJournalReadable() throws {
    let (root, url, journal) = try c43Journal("sync", records: 0)
    defer { try? FileManager.default.removeItem(at: root) }
    let handle = c43Handle("sync", url)
    let reader = StrictWorkerJournalReader()
    var ingested: Int64 = 0
    for index in 1...1200 {
        _ = try journal.append(
            kind: "execution-result", payload: ["note": String(repeating: "x", count: 160)], durable: true)
        guard index % 4 == 0 else { continue }
        let read = try reader.events(from: handle, after: ingested, through: Int64(index))
        #expect(read.map(\.sequence) == Array((ingested + 1)...Int64(index)))
        ingested = Int64(index)
        try reader.release(from: handle, through: ingested)
    }
    let (allocated, size) = try allocatedAndSize(url)
    #expect(allocated < size / 2, "most of what was ingested is freed")
}

// The tail is never punched, and a journal shorter than the margin isn't
// released at all.
@Test func aReleaseKeepsTheJournalsLast64KiB() throws {
    let (root, url, _) = try c43Journal("tail")
    defer { try? FileManager.default.removeItem(at: root) }
    try StrictWorkerJournalReader().release(from: c43Handle("tail", url), through: 400)
    let size = try allocatedAndSize(url).size
    let descriptor = open(url.path, O_RDONLY)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    #expect(Int64(lseek(descriptor, off_t(size - StrictWorkerJournalReader.releaseMargin), seekHole)) == size,
            "no hole in the last 64 KiB")

    let (shortRoot, shortURL, _) = try c43Journal("short", records: 60)
    defer { try? FileManager.default.removeItem(at: shortRoot) }
    let before = try allocatedAndSize(shortURL)
    try StrictWorkerJournalReader().release(from: c43Handle("short", shortURL), through: 60)
    #expect(try allocatedAndSize(shortURL) == before)
    #expect(try dataStart(shortURL) == 0)
}
