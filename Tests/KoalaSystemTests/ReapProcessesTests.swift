// L07G1: reapProcesses(naming:) kills this user's processes whose command
// line names the directory, and only those: not one naming a sibling with the
// same prefix, not one naming nothing.
#if os(Linux)
import Foundation
import Glibc
import KoalaSystem
import Testing

@Test func reapingKillsOnlyTheProcessesThatNameTheDirectory() throws {
    let root = URL(fileURLWithPath: "/tmp/kr-\(UUID().uuidString.prefix(8).lowercased())")
    let run = root.appendingPathComponent("c/abcd1234"), sibling = root.appendingPathComponent("c/abcd12345")
    for url in [run, sibling] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: root) }
    for url in [run, sibling] { FileManager.default.createFile(atPath: url.appendingPathComponent("f").path, contents: Data()) }
    func tail(_ path: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        process.arguments = ["-f", path]
        try process.run()
        return process
    }
    let inside = try tail(run.appendingPathComponent("f").path)
    let beside = try tail(sibling.appendingPathComponent("f").path)
    let elsewhere = try tail("/dev/null")
    // SIGKILL: a child of a Swift test thread inherits a mask that blocks
    // SIGTERM (L07E3).
    defer {
        for process in [inside, beside, elsewhere] where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
    // Each has exec'd once its command line reads tail's.
    for process in [inside, beside, elsewhere] {
        for _ in 0..<100 {
            let line = (try? String(contentsOfFile: "/proc/\(process.processIdentifier)/cmdline", encoding: .utf8)) ?? ""
            if line.hasPrefix("/usr/bin/tail") { break }
            usleep(10_000)
        }
    }
    #expect(try reapProcesses(naming: run.path + "/") == 1)
    inside.waitUntilExit()
    #expect(inside.terminationReason == .uncaughtSignal && inside.terminationStatus == SIGKILL)
    #expect(beside.isRunning && elsewhere.isRunning)
    // Nothing left to reap: none killed.
    #expect(try reapProcesses(naming: run.path + "/") == 0)
}
#endif
