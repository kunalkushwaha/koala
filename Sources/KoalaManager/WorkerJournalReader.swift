import KoalaSystem
import Foundation
import KoalaCore
import KoalaWorker

public struct StrictWorkerJournalReader: WorkerJournalReading, Sendable {
    public let maximumBytes: Int

    public init(maximumBytes: Int = 4 << 20) { self.maximumBytes = maximumBytes }

    public func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] {
        guard sequence >= 0, highWater >= sequence, maximumBytes > 0 else {
            throw ManagerError.journal("invalid read boundary")
        }
        let (output, last) = try records(
            journal: handle.journal, runID: handle.runID,
            workerInstanceID: handle.workerInstanceID, after: sequence, through: highWater)
        guard last == highWater else {
            throw ManagerError.journal("journal ends before authenticated high-water")
        }
        return output
    }

    public func eventsAfterEnd(
        journal: URL, runID: String, workerInstanceID: String, after sequence: Int64
    ) throws -> [WorkerEventInput] {
        guard sequence >= 0, maximumBytes > 0 else {
            throw ManagerError.journal("invalid read boundary")
        }
        return try records(
            journal: journal, runID: runID, workerInstanceID: workerInstanceID,
            after: sequence, through: Int64.max).0
    }

    /// The complete, contiguous records after SEQUENCE through HIGHWATER, and
    /// the last sequence read.
    private func records(
        journal: URL, runID: String, workerInstanceID: String,
        after sequence: Int64, through highWater: Int64
    ) throws -> ([WorkerEventInput], Int64) {
        // L10C: non-blocking, so a FIFO put in the journal's place (by a
        // compromised worker) is refused below instead of blocking here.
        let descriptor = open(journal.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw ManagerError.journal("open errno \(errno)") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0, info.st_size <= maximumBytes else {
            throw ManagerError.journal("unsafe journal file")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data: Data
        do { data = try file.read(upToCount: maximumBytes + 1) ?? Data() }
        catch { throw ManagerError.journal("read failed") }
        guard data.count <= maximumBytes else {
            throw ManagerError.journal("journal grew beyond limit")
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let dates = ISO8601DateFormatter()
        var expected: UInt64 = 1
        var output: [WorkerEventInput] = []
        let pieces = data.split(separator: 0x0a, omittingEmptySubsequences: false)
        // A final nonempty piece has no newline yet and may still be in flight.
        // A trailing newline instead produces an empty final piece. In both
        // cases every piece before the last one is a complete record.
        let completeCount = max(0, pieces.count - 1)
        for line in pieces.prefix(completeCount) {
            guard expected <= UInt64(highWater) else { break }
            let record: WorkerJournalRecord
            do { record = try decoder.decode(WorkerJournalRecord.self, from: Data(line)) }
            catch { throw ManagerError.journal("invalid record") }
            guard record.schemaVersion == 1, record.runId == runID,
                  record.workerInstanceId == workerInstanceID,
                  record.sequence == expected, record.sequence <= UInt64(Int64.max) else {
                throw ManagerError.journal("foreign or noncontiguous record")
            }
            expected += 1
            let signedSequence = Int64(record.sequence)
            if signedSequence > sequence && signedSequence <= highWater {
                output.append(WorkerEventInput(
                    sequence: signedSequence, type: record.kind,
                    metadata: try encoder.encode(record.payload),
                    receivedAt: dates.string(from: record.hostTimestamp)))
            }
        }
        return (output, Int64(expected - 1))
    }
}
