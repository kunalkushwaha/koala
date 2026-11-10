import Foundation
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

private func c43Journal(_ name: String) throws -> (root: URL, url: URL, journal: WorkerJournal) {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("kj-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let url = root.appendingPathComponent("events.jsonl")
    let journal = try WorkerJournal(url: url, runID: "run-\(name)", workerID: "worker-\(name)", limit: 1 << 20)
    // About 300 bytes a record: 60 records span several blocks.
    for index in 1...60 {
        _ = try journal.append(
            kind: "execution-result", payload: ["note": String(repeating: "x", count: 160), "n": "\(index)"],
            durable: false)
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
    #expect(try reader.events(from: handle, after: 0, through: 60).map(\.sequence) == Array(1...60))
    let before = try allocatedAndSize(url)

    try reader.release(from: handle, through: 40)
    let after = try allocatedAndSize(url)
    #expect(after.size == before.size, "the size is kept, so the worker's offsets don't move")
    #expect(after.allocated < before.allocated, "the blocks holding ingested records are freed")
    #expect(try reader.events(from: handle, after: 40, through: 60).map(\.sequence) == Array(41...60))
    #expect(try reader.eventsAfterEnd(
        journal: url, runID: "run-release", workerInstanceID: "worker-release", after: 40
    ).map(\.sequence) == Array(41...60))
    // Records after the ones ingested were never released.
    #expect(throws: ManagerError.self) { try reader.events(from: handle, after: 2, through: 60) }

    // Everything ingested: nothing to read, and the worker keeps appending.
    try reader.release(from: handle, through: 60)
    #expect(try reader.events(from: handle, after: 60, through: 60).isEmpty)
    _ = try journal.append(kind: "execution-intent", payload: [:], durable: false)
    _ = try journal.append(kind: "execution-started", payload: [:], durable: false)
    let more = try reader.events(from: handle, after: 60, through: 62)
    #expect(more.map(\.sequence) == [61, 62])
    #expect(more.map(\.type) == ["execution-intent", "execution-started"])
    #expect(try allocatedAndSize(url).allocated <= 8192, "only the last blocks stay allocated")
}

@Test func maximumBytesBoundsWhatIsKeptNotTheFilesLength() throws {
    let (root, url, _) = try c43Journal("bound")
    defer { try? FileManager.default.removeItem(at: root) }
    let handle = c43Handle("bound", url)
    let small = StrictWorkerJournalReader(maximumBytes: 8192)
    #expect(throws: ManagerError.self) { try small.events(from: handle, after: 0, through: 60) }
    try StrictWorkerJournalReader().release(from: handle, through: 55)
    #expect(try small.events(from: handle, after: 55, through: 60).map(\.sequence) == Array(56...60))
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
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("link", url), through: 60) }
    #expect(try allocatedAndSize(url) == before)
    try FileManager.default.removeItem(at: other)

    // Another run's records: refused before anything is freed.
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("someone-else", url), through: 60) }
    #expect(try allocatedAndSize(url) == before)

    // Bytes that aren't records at all.
    let foreign = root.appendingPathComponent("foreign.jsonl")
    try Data(String(repeating: "not a journal record\n", count: 3000).utf8).write(to: foreign)
    try #require(chmod(foreign.path, 0o600) == 0)
    let foreignBefore = try allocatedAndSize(foreign)
    #expect(throws: ManagerError.self) { try reader.release(from: c43Handle("link", foreign), through: 1) }
    #expect(try allocatedAndSize(foreign) == foreignBefore)
}
