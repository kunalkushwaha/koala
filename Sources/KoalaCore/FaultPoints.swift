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
/// crash was injected. A marker given as a bare file name is beside the
/// fault file (S04A2A: a sandboxed worker can write only its run directory).
///
/// S04A2B1: a child that can read no file (an App-Sandboxed helper) is
/// handed its point in `KOALA_FAULT_POINT` by its parent, and exits there;
/// the parent claims the marker when it sees the child exit with
/// `exitStatus`.
public enum FaultPoints {
    public static let exitStatus: Int32 = 86

    /// The armed point, from a fault file's bytes; nil for an empty or
    /// malformed file, or one with no point. A bare file name as the marker
    /// is resolved in DIRECTORY (the fault file's), and refused without one.
    public static func parse(
        _ data: Data, directory: String? = nil
    ) -> (point: String, marker: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let point = object["point"] as? String, !point.isEmpty,
              let marker = object["marker"] as? String, !marker.isEmpty else { return nil }
        if marker.hasPrefix("/") { return (point, marker) }
        guard let directory, directory.hasPrefix("/"), !marker.contains("/"),
              marker != ".", marker != ".." else { return nil }
        return (point, directory + "/" + marker)
    }

    /// Creates the marker unless it exists. Returns whether this call created
    /// it: the crash happens only then. PID is the process that crashes
    /// (a child's, when its parent claims for it).
    public static func claim(marker: String, point: String, pid: Int32 = getpid()) -> Bool {
        let descriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let record = "{\"point\":\"\(point)\",\"pid\":\(pid),\"time\":\(Int(Date().timeIntervalSince1970))}\n"
        _ = record.withCString { write(descriptor, $0, strlen($0)) }
        fsync(descriptor)
        return true
    }

#if KOALA_FAULT_POINTS
    public static let compiledIn = true

    /// Read at every hit, so a harness can arm the next point without
    /// restarting the process.
    public static func hit(_ point: String) {
        let environment = ProcessInfo.processInfo.environment
        if environment["KOALA_FAULT_POINT"] == point { Darwin._exit(exitStatus) }
        guard let path = environment["KOALA_FAULT_FILE"],
              let data = FileManager.default.contents(atPath: path),
              let armed = parse(data, directory: (path as NSString).deletingLastPathComponent),
              armed.point == point, claim(marker: armed.marker, point: point) else { return }
        Darwin._exit(exitStatus)
    }

    /// S04A2A: the fault file for a process spawned with its own DIRECTORY
    /// (a worker's run directory). A point with PREFIX armed in this
    /// process's fault file is handed over: written there, with its marker
    /// beside it. Returns the file's path, for the child's `KOALA_FAULT_FILE`.
    public static func handOver(prefix: String, to directory: String) -> String {
        let path = directory + "/fault.json"
        guard let own = ProcessInfo.processInfo.environment["KOALA_FAULT_FILE"],
              let data = FileManager.default.contents(atPath: own),
              let armed = parse(data, directory: (own as NSString).deletingLastPathComponent),
              armed.point.hasPrefix(prefix),
              let bytes = try? JSONSerialization.data(
                withJSONObject: ["point": armed.point, "marker": "fault-marker.json"]) else { return path }
        FileManager.default.createFile(atPath: path, contents: bytes, attributes: [.posixPermissions: 0o600])
        return path
    }

    /// S04A2B1: the point with PREFIX armed in this process's fault file,
    /// for a child that can read no file, if its marker doesn't exist yet.
    /// The child gets `KOALA_FAULT_POINT=<point>`; a point it never
    /// reaches is handed to the next child too.
    public static func armedForChild(prefix: String) -> (point: String, marker: String)? {
        guard let own = ProcessInfo.processInfo.environment["KOALA_FAULT_FILE"],
              let data = FileManager.default.contents(atPath: own),
              let armed = parse(data, directory: (own as NSString).deletingLastPathComponent),
              armed.point.hasPrefix(prefix) else { return nil }
        var status = stat()
        guard lstat(armed.marker, &status) != 0, errno == ENOENT else { return nil }
        return armed
    }

    /// S04A2B1: a child handed ARMED has exited with STATUS (`waitpid`'s).
    /// If it exited at the point, claims the marker for it. Returns whether
    /// it did.
    @discardableResult
    public static func childExited(
        _ armed: (point: String, marker: String), pid: Int32, status: Int32
    ) -> Bool {
        guard status & 0x7f == 0, (status >> 8) & 0xff == exitStatus else { return false }
        return claim(marker: armed.marker, point: armed.point, pid: pid)
    }
#else
    public static let compiledIn = false

    @inline(__always) public static func hit(_ point: String) {}
#endif
}
