import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteValue: Sendable {
    case integer(Int64)
    case text(String)
    case null
}

final class SQLiteConnection: @unchecked Sendable {
    private(set) var handle: OpaquePointer?
    /// C53: virtual-machine steps of every statement, for tests that check the
    /// store's hot queries search indexes rather than scan history.
    private(set) var statementSteps: Int64 = 0

    init(path: String, readOnly: Bool = false) throws {
        var database: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let database { sqlite3_close_v2(database) }
            throw StateStoreError.sqlite(code: result, message: message)
        }
        handle = database
        sqlite3_extended_result_codes(database, 1)
        sqlite3_busy_timeout(database, 5_000)
    }

    deinit { close() }

    func close() {
        if let handle {
            sqlite3_close_v2(handle)
            self.handle = nil
        }
    }

    func configure() throws {
        try executeScript("PRAGMA foreign_keys = ON;")
        let mode = try scalarText("PRAGMA journal_mode = WAL;")
        guard mode.lowercased() == "wal" else {
            throw StateStoreError.migrationFailed("WAL journal mode unavailable: \(mode)")
        }
        try executeScript("PRAGMA synchronous = FULL;")
        guard try scalarInt("PRAGMA foreign_keys;") == 1 else {
            throw StateStoreError.migrationFailed("foreign keys did not enable")
        }
    }

    func executeScript(_ sql: String) throws {
        guard let handle else { throw StateStoreError.sqlite(code: SQLITE_MISUSE, message: "closed") }
        var error: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &error)
        if result != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw mapped(result, message: message)
        }
    }

    @discardableResult
    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int32 {
        let statement = try prepare(sql)
        defer { finalize(statement) }
        try bind(values, to: statement)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else { throw error(result) }
        return sqlite3_changes(handle)
    }

    func rows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let statement = try prepare(sql)
        defer { finalize(statement) }
        try bind(values, to: statement)
        var output: [[String: SQLiteValue]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return output }
            guard result == SQLITE_ROW else { throw error(result) }
            var row: [String: SQLiteValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    row[name] = .integer(sqlite3_column_int64(statement, index))
                case SQLITE_TEXT:
                    row[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                default:
                    row[name] = .null
                }
            }
            output.append(row)
        }
    }

    private func finalize(_ statement: OpaquePointer?) {
        statementSteps &+= Int64(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0))
        sqlite3_finalize(statement)
    }

    func scalarInt(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64 {
        guard let value = try rows(sql, values).first?.values.first,
              case .integer(let integer) = value else {
            throw StateStoreError.sqlite(code: SQLITE_MISMATCH, message: "integer result required")
        }
        return integer
    }

    func scalarText(_ sql: String, _ values: [SQLiteValue] = []) throws -> String {
        guard let value = try rows(sql, values).first?.values.first,
              case .text(let text) = value else {
            throw StateStoreError.sqlite(code: SQLITE_MISMATCH, message: "text result required")
        }
        return text
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try executeScript("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try executeScript("COMMIT;")
            return value
        } catch {
            try? executeScript("ROLLBACK;")
            throw error
        }
    }

    func backup(to destination: URL) throws {
        guard let handle else { throw StateStoreError.sqlite(code: SQLITE_MISUSE, message: "closed") }
        try? FileManager.default.removeItem(at: destination)
        let target = try SQLiteConnection(path: destination.path)
        guard let targetHandle = target.handle,
              let backup = sqlite3_backup_init(targetHandle, "main", handle, "main") else {
            throw target.error(sqlite3_errcode(target.handle))
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw target.error(finish == SQLITE_OK ? step : finish)
        }
        target.close()
        // A backup of a WAL database retains WAL mode in its header. Open it
        // read/write so SQLite may create transient shared-memory state while
        // running the verification, then close it before migration begins.
        let verify = try SQLiteConnection(path: destination.path)
        guard try verify.scalarText("PRAGMA integrity_check;") == "ok" else {
            throw StateStoreError.migrationFailed("backup integrity check failed")
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle else { throw StateStoreError.sqlite(code: SQLITE_MISUSE, message: "closed") }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw error(result) }
        return statement
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let integer): result = sqlite3_bind_int64(statement, index, integer)
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, sqliteTransient)
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw error(result) }
        }
    }

    private func error(_ code: Int32) -> StateStoreError {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed"
        return mapped(code, message: message)
    }

    private func mapped(_ code: Int32, message: String) -> StateStoreError {
        let primary = code & 0xff
        switch primary {
        case SQLITE_FULL: return .databaseFull
        case SQLITE_BUSY, SQLITE_LOCKED: return .busy
        case SQLITE_CONSTRAINT: return .constraint(message)
        default: return .sqlite(code: code, message: message)
        }
    }
}

extension Dictionary where Key == String, Value == SQLiteValue {
    func integer(_ key: String) -> Int64? {
        guard case .integer(let value) = self[key] else { return nil }
        return value
    }

    func text(_ key: String) -> String? {
        guard case .text(let value) = self[key] else { return nil }
        return value
    }
}
