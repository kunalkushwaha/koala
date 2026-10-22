// L08A: installSignalSource delivers a signal promptly while the main thread
// idles: with nothing blocked anywhere, and with Swift's pool threads blocking
// it and the main thread not (the state `koala exec` runs in). With a dispatch
// signal source alone (the old way) the second fails: `koala exec` ignored
// Ctrl-C until its command ended (W09A1 on Linux).
#if os(Linux)
import Foundation
import Glibc
import KoalaSystem
import Testing

@Test(arguments: ["signal-source", "signal-source-blocked"])
func aSignalReachesItsSourceWhileTheMainThreadIdles(mode: String) throws {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    var probe: String?
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent("KoalaConfinementProbe").path
        if FileManager.default.isExecutableFile(atPath: candidate) { probe = candidate; break }
        directory.deleteLastPathComponent()
    }
    let program = try #require(probe)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = [mode]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
    var ready = [UInt8](repeating: 0, count: 6)
    #expect(read(output.fileHandleForReading.fileDescriptor, &ready, 6) == 6)
    let sent = Date()
    kill(process.processIdentifier, SIGINT)
    for _ in 0..<50 where process.isRunning { usleep(100_000) }
    #expect(!process.isRunning && process.terminationReason == .exit && process.terminationStatus == 130,
            "SIGINT reached the source within 5 s")
    #expect(Date().timeIntervalSince(sent) < 5)
}
#endif
