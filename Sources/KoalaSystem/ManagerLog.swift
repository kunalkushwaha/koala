import Foundation

/// C38 (#217): one line of `manager.log`, with the time it was written, so a
/// sleep, a wake and what followed can be put in order. UTC ISO 8601 with
/// milliseconds, then `[koala-manager]` as before.
public enum ManagerLog {
    public static func line(_ message: String, at date: Date = Date()) -> String {
        "\(timestamp(date)) [koala-manager] \(message)\n"
    }

    /// Writes one line to standard error (the manager's `manager.log`).
    public static func write(_ message: String) {
        FileHandle.standardError.write(Data(line(message).utf8))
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
