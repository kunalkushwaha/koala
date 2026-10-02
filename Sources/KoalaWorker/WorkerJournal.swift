import Darwin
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
    private var bytes: Int
    private var sequence: UInt64

    public init(url: URL, runID: String, workerID: String, limit: Int = 4 << 20) throws {
        guard limit > 0 else { throw WorkerError.invalidPlan("journal limit") }
        descriptor = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw WorkerError.backend("open journal: \(errno)") }
        var statValue = stat(); guard fstat(descriptor, &statValue) == 0,
              (statValue.st_mode & S_IFMT) == S_IFREG, statValue.st_uid == geteuid(),
              fchmod(descriptor, 0o600) == 0 else {
            close(descriptor); throw WorkerError.invalidPlan("unsafe journal")
        }
        self.runID = runID; self.workerID = workerID; self.limit = limit
        self.bytes = Int(statValue.st_size)
        do {
            guard bytes <= limit else { throw WorkerError.invalidPlan("journal exceeds limit") }
            let existing = try Data(contentsOf: url)
            guard existing.isEmpty || existing.last == 0x0a else {
                throw WorkerError.invalidPlan("incomplete journal tail")
            }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            var prior: UInt64 = 0
            for line in existing.split(separator: 0x0a) {
                let record = try decoder.decode(WorkerJournalRecord.self, from: Data(line))
                guard record.runId == runID, record.workerInstanceId == workerID,
                      record.sequence == prior + 1 else {
                    throw WorkerError.invalidPlan("invalid journal prefix")
                }
                prior = record.sequence
            }
            sequence = prior
        } catch {
            close(descriptor); throw error
        }
    }

    deinit { close(descriptor) }

    public var highWater: UInt64 { lock.withLock { sequence } }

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
            guard bytes + data.count <= limit else { throw WorkerError.journalFull }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.write(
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
            bytes += data.count; sequence = record.sequence
            return record
        }
    }
}
