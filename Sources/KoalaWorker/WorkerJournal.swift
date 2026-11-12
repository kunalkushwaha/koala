import KoalaSystem
import Foundation

public struct WorkerJournalRecord: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let runId: String
    public let workerInstanceId: String
    public let sequence: UInt64
    public let kind: String
    public let hostTimestamp: Date
    public let payload: [String: String]
}

public final class WorkerJournal: @unchecked Sendable {
    private let descriptor: Int32
    private let runID: String
    private let workerID: String
    private let limit: Int
    private let lock = NSLock()
    private var sequence: UInt64
    private var recoveredRecords: [WorkerJournalRecord]
    /// How many of `recoveredRecords` were found at open.
    private var recoveredCount = 0
    /// C43: appended records kept in memory (tests and diagnostics read them).
    static let recentRecords = 1024

    public init(url: URL, runID: String, workerID: String, limit: Int = 4 << 20) throws {
        guard limit > 0 else { throw WorkerError.invalidPlan("journal limit") }
        let opened = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw WorkerError.backend("open journal: \(errno)") }
        descriptor = opened
        self.runID = runID; self.workerID = workerID; self.limit = limit
        self.sequence = 0; self.recoveredRecords = []
        // If recovery throws, deinit closes the descriptor: every stored
        // property is set, so it runs. Closing here as well would close the
        // number twice, after another thread may have reused it.
        let recovered = try Self.recover(
            descriptor: descriptor, runID: runID, workerID: workerID, limit: limit)
        sequence = recovered.sequence
        recoveredRecords = recovered.records; recoveredCount = recovered.records.count
    }

    public init(
        inheritedDescriptor: Int32, runID: String, workerID: String,
        limit: Int = 4 << 20
    ) throws {
        guard inheritedDescriptor >= 3, limit > 0 else {
            throw WorkerError.invalidPlan("inherited journal descriptor")
        }
        let copied = fcntl(inheritedDescriptor, F_DUPFD_CLOEXEC, 20)
        guard copied >= 0 else { throw WorkerError.backend("duplicate journal: \(errno)") }
        descriptor = copied
        self.runID = runID; self.workerID = workerID; self.limit = limit
        self.sequence = 0; self.recoveredRecords = []
        // If recovery throws, deinit closes the descriptor: every stored
        // property is set, so it runs. Closing here as well would close the
        // number twice, after another thread may have reused it.
        let recovered = try Self.recover(
            descriptor: descriptor, runID: runID, workerID: workerID, limit: limit)
        sequence = recovered.sequence
        recoveredRecords = recovered.records; recoveredCount = recovered.records.count
    }

    deinit { close(descriptor) }

    public var highWater: UInt64 { lock.withLock { sequence } }

    /// The records found at open, then the most recent appended ones (C43).
    public var records: [WorkerJournalRecord] { lock.withLock { recoveredRecords } }

    private static func recover(
        descriptor: Int32, runID: String, workerID: String, limit: Int
    ) throws -> (bytes: Int, sequence: UInt64, records: [WorkerJournalRecord]) {
        var statValue = stat()
        guard fstat(descriptor, &statValue) == 0,
              (statValue.st_mode & S_IFMT) == S_IFREG,
              statValue.st_uid == geteuid(), statValue.st_mode & 0o077 == 0,
              fchmod(descriptor, 0o600) == 0,
              statValue.st_size >= 0, statValue.st_size <= limit else {
            throw WorkerError.invalidPlan("unsafe journal")
        }
        let bytes = Int(statValue.st_size)
        var existing = Data(count: bytes)
        if bytes > 0 {
            let count = try existing.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                var offset = 0
                while offset < bytes {
                    let value = pread(descriptor, base.advanced(by: offset), bytes - offset, off_t(offset))
                    if value < 0 {
                        if errno == EINTR { continue }
                        throw WorkerError.backend("read journal: \(errno)")
                    }
                    guard value > 0 else { throw WorkerError.invalidPlan("short journal read") }
                    offset += value
                }
                return offset
            }
            guard count == bytes else { throw WorkerError.invalidPlan("short journal") }
        }
        guard existing.isEmpty || existing.last == 0x0a else {
            throw WorkerError.invalidPlan("incomplete journal tail")
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var prior: UInt64 = 0
        var records: [WorkerJournalRecord] = []
        for line in existing.split(separator: 0x0a) {
            let record = try decoder.decode(WorkerJournalRecord.self, from: Data(line))
            guard record.runId == runID, record.workerInstanceId == workerID,
                  record.sequence == prior + 1 else {
                throw WorkerError.invalidPlan("invalid journal prefix")
            }
            prior = record.sequence
            records.append(record)
        }
        return (bytes, prior, records)
    }

    @discardableResult public func append(
        kind: String, payload: [String: String] = [:], durable: Bool
    ) throws -> WorkerJournalRecord {
        try lock.withLock {
            guard !kind.isEmpty, kind.utf8.count <= 256 else {
                throw WorkerError.invalidPlan("journal kind")
            }
            let record = WorkerJournalRecord(
                schemaVersion: 1, runId: runID, workerInstanceId: workerID,
                sequence: sequence + 1, kind: kind, hostTimestamp: Date(), payload: payload)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(record); data.append(0x0a)
            // C43 (#427): the manager frees the space of records it has
            // stored (a hole; the size is kept), so only the blocks still
            // allocated count against the limit, not the file's length.
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                throw WorkerError.backend("stat journal: \(errno)")
            }
            guard Int(status.st_blocks) * 512 + data.count <= limit else {
                throw WorkerError.journalFull
            }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = LibC.write(
                        descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw WorkerError.backend("write journal: \(errno)")
                    }
                    offset += count
                }
            }
            if durable && fsync(descriptor) != 0 {
                throw WorkerError.backend("fsync journal: \(errno)")
            }
            sequence = record.sequence
            // C43: the records found at open, then only the most recent ones
            // appended, so memory doesn't grow with the run.
            recoveredRecords.append(record)
            if recoveredRecords.count > recoveredCount + Self.recentRecords {
                recoveredRecords.removeSubrange(recoveredCount..<recoveredCount + 256)
            }
            return record
        }
    }
}
