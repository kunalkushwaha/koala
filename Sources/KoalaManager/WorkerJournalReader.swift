import KoalaSystem
import Foundation
import KoalaCore
import KoalaWorker

public struct StrictWorkerJournalReader: WorkerJournalReading, Sendable {
    public let maximumBytes: Int

    /// C43A (#437): a release never punches the journal's last 64 KiB. While
    /// the worker appends and fsyncs, APFS refills holes punched near the
    /// tail with allocated zeros, and `SEEK_DATA` then points at them.
    public static let releaseMargin: Int64 = 64 * 1024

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

    /// C43 (#427): releases the blocks of HANDLE's journal that hold only
    /// records through SEQUENCE, which the store has ingested: a hole is
    /// punched, the size is kept, and the worker keeps appending. Nothing is
    /// released unless the bytes are this run's own records, and the file has
    /// exactly one name (a compromised worker can't point it at another file).
    public func release(from handle: ManagedWorkerHandle, through sequence: Int64) throws {
        guard sequence > 0, maximumBytes > 0 else { return }
        let descriptor = open(
            handle.journal.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw ManagerError.journal("open errno \(errno)") }
        defer { close(descriptor) }
        let info = try checked(descriptor)
        guard info.st_nlink == 1 else { throw ManagerError.journal("unsafe journal file") }
        let scan = try scanned(
            descriptor, size: Int64(info.st_size), runID: handle.runID,
            workerInstanceID: handle.workerInstanceID, through: sequence)
        guard let last = scan.records.last(where: { $0.record.sequence <= UInt64(sequence) }) else {
            return
        }
        // Whole blocks only, ending at or before the block that holds the
        // record's last byte: a reader skips to the first newline in what is
        // kept, so every record before it must be ingested.
        // C43A: from the file system's first data, so zeros APFS refilled are
        // punched again, and never within `releaseMargin` of the tail.
        let block = Int64(max(info.st_blksize, 4096))
        let from = scan.dataStart / block * block
        let through = min(
            (last.end - 1) / block * block,
            (Int64(info.st_size) - Self.releaseMargin) / block * block)
        guard through > from else { return }
        guard punchHole(descriptor, offset: from, length: through - from) == 0 else {
            throw ManagerError.journal("release errno \(errno)")
        }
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
        let info = try checked(descriptor)
        let scan = try scanned(
            descriptor, size: Int64(info.st_size), runID: runID,
            workerInstanceID: workerInstanceID, through: highWater)
        // C43: records before the first kept one were released only once
        // ingested, so none after SEQUENCE may be missing.
        if let first = scan.records.first, first.record.sequence > UInt64(sequence) + 1 {
            throw ManagerError.journalReleased("journal released past the ingested records")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let dates = ISO8601DateFormatter()
        var output: [WorkerEventInput] = []
        for item in scan.records {
            let signedSequence = Int64(item.record.sequence)
            if signedSequence > sequence && signedSequence <= highWater {
                output.append(WorkerEventInput(
                    sequence: signedSequence, type: item.record.kind,
                    metadata: try encoder.encode(item.record.payload),
                    receivedAt: dates.string(from: item.record.hostTimestamp)))
            }
        }
        let last = scan.records.last.map { Int64($0.record.sequence) }
            ?? (scan.start == 0 ? 0 : sequence)
        return (output, last)
    }

    /// L10C: the open journal is a regular file of this user, 0600.
    private func checked(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0 else {
            throw ManagerError.journal("unsafe journal file")
        }
        return info
    }

    private struct Scanned {
        /// Where the kept data starts (0 when nothing was released).
        let start: Int64
        /// C43A: where the file system's data starts (`SEEK_DATA`), zeros
        /// that APFS refilled included; a release punches from here.
        let dataStart: Int64
        /// Each complete record through HIGHWATER, with the offset just past it.
        let records: [(record: WorkerJournalRecord, end: Int64)]
    }

    /// The complete, contiguous records from the journal's first kept data
    /// through HIGHWATER. C43: released blocks are holes; reading starts at
    /// the first data, after the first newline when that isn't the file's
    /// start (the kept block can begin inside an ingested record), and
    /// `maximumBytes` bounds what is kept, not the file's size.
    private func scanned(
        _ descriptor: Int32, size: Int64, runID: String, workerInstanceID: String,
        through highWater: Int64
    ) throws -> Scanned {
        guard let dataStart = firstData(descriptor), dataStart < size else {
            return Scanned(start: size, dataStart: size, records: [])
        }
        var start = dataStart
        guard size - start <= maximumBytes else {
            throw ManagerError.journal("journal grew beyond limit")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var data: Data
        do {
            try file.seek(toOffset: UInt64(start))
            data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        } catch { throw ManagerError.journal("read failed") }
        guard data.count <= maximumBytes else {
            throw ManagerError.journal("journal grew beyond limit")
        }
        // C43A: released bytes can read as zeros the file system allocated
        // again (APFS); a record never starts with one, so skip them.
        guard let first = data.firstIndex(where: { $0 != 0 }) else {
            return Scanned(start: size, dataStart: dataStart, records: [])
        }
        if first > data.startIndex {
            start += Int64(first - data.startIndex)
            data = Data(data.suffix(from: first))
        }
        var offset = start
        if start > 0 {
            guard let newline = data.firstIndex(of: 0x0a) else {
                return Scanned(start: start, dataStart: dataStart, records: [])
            }
            offset += Int64(newline - data.startIndex + 1)
            data = data.suffix(from: newline + 1)
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var expected: UInt64? = start == 0 ? 1 : nil
        var output: [(record: WorkerJournalRecord, end: Int64)] = []
        let pieces = data.split(separator: 0x0a, omittingEmptySubsequences: false)
        // A final nonempty piece has no newline yet and may still be in flight.
        // A trailing newline instead produces an empty final piece. In both
        // cases every piece before the last one is a complete record.
        let completeCount = max(0, pieces.count - 1)
        for line in pieces.prefix(completeCount) {
            if let expected, expected > UInt64(highWater) { break }
            let record: WorkerJournalRecord
            do { record = try decoder.decode(WorkerJournalRecord.self, from: Data(line)) }
            catch { throw ManagerError.journal("invalid record") }
            guard record.schemaVersion == 1, record.runId == runID,
                  record.workerInstanceId == workerInstanceID,
                  record.sequence == (expected ?? record.sequence), record.sequence > 0,
                  record.sequence <= UInt64(Int64.max) else {
                throw ManagerError.journal("foreign or noncontiguous record")
            }
            if record.sequence > UInt64(highWater) { break }
            expected = record.sequence + 1
            offset += Int64(line.count + 1)
            output.append((record, offset))
        }
        return Scanned(start: start, dataStart: dataStart, records: output)
    }
}
