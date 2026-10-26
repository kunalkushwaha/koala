// L09D: CoreDumps.off, in a child process (the fixture), as the manager and
// the helpers use it: what the process keeps, and what a program it starts
// inherits.
#if os(Linux)
import Foundation
import Testing
@testable import KoalaSystem

private func probe() throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent("KoalaConfinementProbe").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private func lines(_ arguments: [String]) throws -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try probe())
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}

@Suite struct CoreDumpsTests {
    @Test func aProgramStartsDumpableWithMemoryInItsCore() throws {
        // The control: without CoreDumps.off, a core would hold memory.
        let state = try lines(["core-state"])
        #expect(state.count == 1 && state[0].hasPrefix("dumpable=1 ") && !state[0].contains("filter=00000000"), "\(state)")
    }

    @Test func noneLeavesNoCoreAndItsChildrenNoMemory() throws {
        let state = try lines(["core-dumps-off", "none"])
        // Itself: not dumpable (the kernel writes no core), no memory, no limit.
        // Its child: dumpable again (exec resets it), but no memory and RLIMIT_CORE 0.
        #expect(state == ["dumpable=0 filter=00000000 core=0", "dumpable=1 filter=00000000 core=0"], "\(state)")
    }

    @Test func registersOnlyStaysDumpableWithoutMemory() throws {
        let state = try lines(["core-dumps-off", "registers"])
        #expect(state == ["dumpable=1 filter=00000000 core=0", "dumpable=1 filter=00000000 core=0"], "\(state)")
    }
}
#endif
