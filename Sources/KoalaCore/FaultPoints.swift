import Darwin
import Foundation

/// S04A: named crash points in Koala's own processes, for crash
/// qualification. `hit` does nothing unless the build sets `-D
/// KOALA_FAULT_POINTS`. Release builds never read the fault file, and don't
/// contain its variable's name (`package-release.sh` checks).
///
/// In a test build, `KOALA_FAULT_FILE` names a JSON file `{"point": NAME,
/// "marker": PATH}`, read at every `hit`. When `hit(NAME)` runs
/// and the marker doesn't exist, it creates the marker (point, PID, time),
/// syncs it, and exits at once with `exitStatus`. The marker makes the crash
/// one-shot (the relaunched process passes the same point), and proves the
/// crash was injected.
public enum FaultPoints {
    public static let exitStatus: Int32 = 86

    /// The armed point, from a fault file's bytes; nil for an empty or
    /// malformed file, or one with no point.
    public static func parse(_ data: Data) -> (point: String, marker: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let point = object["point"] as? String, !point.isEmpty,
              let marker = object["marker"] as? String, marker.hasPrefix("/") else { return nil }
        return (point, marker)
    }

    /// Creates the marker unless it exists. Returns whether this call created
    /// it: the crash happens only then.
    public static func claim(marker: String, point: String) -> Bool {
        let descriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let record = "{\"point\":\"\(point)\",\"pid\":\(getpid()),\"time\":\(Int(Date().timeIntervalSince1970))}\n"
        _ = record.withCString { write(descriptor, $0, strlen($0)) }
        fsync(descriptor)
        return true
    }

#if KOALA_FAULT_POINTS
    public static let compiledIn = true

    /// Read at every hit, so a harness can arm the next point without
    /// restarting the process.
    public static func hit(_ point: String) {
        guard let path = ProcessInfo.processInfo.environment["KOALA_FAULT_FILE"],
              let data = FileManager.default.contents(atPath: path), let armed = parse(data),
              armed.point == point, claim(marker: armed.marker, point: point) else { return }
        Darwin._exit(exitStatus)
    }
#else
    public static let compiledIn = false

    @inline(__always) public static func hit(_ point: String) {}
#endif
}
