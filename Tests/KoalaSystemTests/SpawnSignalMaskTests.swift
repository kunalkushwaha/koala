// L09G: a program spawned from a thread that blocks signals (as Swift's
// threads do) starts with none blocked; an ignored signal stays ignored.
#if os(Linux)
import Foundation
import Glibc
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

/// The probe's `signal-mask` lines, spawned by `spawn` on a thread that
/// blocks SIGTERM, SIGINT, SIGHUP and SIGXCPU, with SIGPIPE ignored.
private func spawnedMask(_ spawn: (String, [UnsafeMutablePointer<CChar>?], [UnsafeMutablePointer<CChar>?], Int32, inout pid_t) -> Int32) throws -> (blockedHere: Bool, lines: [String]) {
    let path = try probe()
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw POSIXError(.EIO) }
    var blocked = sigset_t(), previous = sigset_t(), now = sigset_t()
    sigemptyset(&blocked)
    for number in [SIGTERM, SIGINT, SIGHUP, SIGXCPU] { sigaddset(&blocked, number) }
    pthread_sigmask(SIG_BLOCK, &blocked, &previous)
    let oldPipe = signal(SIGPIPE, SIG_IGN)
    pthread_sigmask(SIG_BLOCK, nil, &now)
    let blockedHere = sigismember(&now, SIGTERM) == 1
    let values: [String] = [path, "signal-mask"]
    var argv = values.map { strdup($0) }; argv.append(nil)
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    var pid: pid_t = 0
    let started = spawn(path, argv, envp, ends[1], &pid)
    pthread_sigmask(SIG_SETMASK, &previous, nil)
    signal(SIGPIPE, oldPipe)
    close(ends[1])
    guard started == 0 else { close(ends[0]); throw POSIXError(.EIO) }
    let output = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true).readDataToEndOfFile()
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return (blockedHere, String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init))
}

@Suite(.serialized) struct SpawnSignalMaskTests {
    @Test func spawnMappedStartsWithNoSignalBlocked() throws {
        let result = try spawnedMask { path, argv, envp, out, pid in
            spawnMapped(path, argv, envp, map: [(source: out, target: 1), (source: 2, target: 2)], pid: &pid)
        }
        #expect(result.blockedHere, "the control: this thread blocked SIGTERM")
        #expect(result.lines.contains("SigBlk: 0000000000000000"), "\(result.lines)")
        // SIGPIPE (13) stays ignored: exec keeps an ignored signal, and Koala's programs ignore it anyway.
        let ignored = result.lines.first { $0.hasPrefix("SigIgn:") }.flatMap { UInt64($0.dropFirst(8), radix: 16) } ?? 0
        #expect(ignored & (1 << 12) != 0, "\(result.lines)")
    }

    @Test func spawnInheritingOnlyStartsWithNoSignalBlocked() throws {
        let result = try spawnedMask { path, argv, envp, out, pid in
            spawnInheritingOnly(path, argv, envp, inherit: [], stdout: out, stderr: 2, pid: &pid)
        }
        #expect(result.blockedHere)
        #expect(result.lines.contains("SigBlk: 0000000000000000"), "\(result.lines)")
    }
}
#endif
