import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// C38 (#217): one line of `manager.log`, with the time it was written, so a
/// sleep, a wake and what followed can be put in order. UTC ISO 8601 with
/// milliseconds, then `[koala-manager]` as before.
public enum ManagerLog {
    public static func line(_ message: String, at date: Date = Date()) -> String {
        "\(timestamp(date)) [koala-manager] \(message)\n"
    }

    /// Writes one line to standard error (the manager's `manager.log`).
    /// Never traps: a line that can't be written is dropped (#420 review).
    public static func write(_ message: String) {
        _ = write(line(message), to: STDERR_FILENO)
    }

    public enum Outcome: Equatable {
        case written
        /// The line was dropped; `errno` from `write(2)`.
        case dropped(Int32)
    }

    /// Writes `text` with `write(2)` in a loop. `FileHandle.write(_:)` traps on
    /// any error, and every manager line now comes here, so a full disk, an
    /// I/O error or a file-size limit would have ended the manager on its next
    /// line. Retries an interrupted write; retries a would-block write for at
    /// most ~100 ms; any other error drops the line. A log line is never worth
    /// the manager.
    @discardableResult
    static func write(_ text: String, to descriptor: Int32) -> Outcome {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { buffer -> Outcome in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return .written }
            var offset = 0, waits = 0
            while offset < buffer.count {
                #if canImport(Darwin)
                let count = Darwin.write(descriptor, base + offset, buffer.count - offset)
                #else
                let count = Glibc.write(descriptor, base + offset, buffer.count - offset)
                #endif
                if count > 0 { offset += count; continue }
                let error = count < 0 ? errno : EIO
                if error == EINTR { continue }
                if (error == EAGAIN || error == EWOULDBLOCK) && waits < 100 { waits += 1; usleep(1_000); continue }
                return .dropped(error)
            }
            return .written
        }
    }

    static func timestamp(_ date: Date) -> String {
        // Whole milliseconds, rounded down, so the stamp never runs ahead.
        let milliseconds = Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
        var seconds = time_t(milliseconds / 1_000)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                      Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1, Int(parts.tm_mday),
                      Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec), Int(milliseconds % 1_000))
    }
}
