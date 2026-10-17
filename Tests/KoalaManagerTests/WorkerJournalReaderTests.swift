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
