import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Testing
@testable import KoalaSystem

// C38 (#217): each manager.log line says when it was written (UTC, ms), so a
// sleep, a wake and what followed can be put in order.

@Test func aManagerLogLineStartsWithItsUTCTime() {
    let date = Date(timeIntervalSince1970: 1_794_055_144.717_9)  // 2026-11-07T12:39:04.7179Z
    #expect(ManagerLog.line("host routes uncertain (system sleep): sessions suspended", at: date)
        == "2026-11-07T12:39:04.717Z [koala-manager] host routes uncertain (system sleep): sessions suspended\n")
}

@Test func aManagerLogTimeIsPaddedAndRoundedDown() {
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 1_794_009_600.009_99)) == "2026-11-07T00:00:00.009Z")
    // The last millisecond of a day doesn't round up into the next.
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 1_794_095_999.999_9)) == "2026-11-07T23:59:59.999Z")
}

// #420 review: a log line that can't be written is dropped; the manager
// doesn't trap (FileHandle.write did, on a full disk or an I/O error).

@Test func aManagerLogLineReachesItsDescriptor() throws {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
    defer { close(fds[0]) }
    #expect(ManagerLog.write("one line\n", to: fds[1]) == .written)
    close(fds[1])
    var buffer = [UInt8](repeating: 0, count: 64)
    let count = read(fds[0], &buffer, buffer.count)
    #expect(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self) == "one line\n")
}

@Test func aManagerLogWriteToABadDescriptorIsDropped() {
    #expect(ManagerLog.write("lost\n", to: -1) == .dropped(EBADF))
}

@Test func aManagerLogWriteToAClosedReaderIsDropped() throws {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
    close(fds[0])
    defer { close(fds[1]) }
    let previous = signal(SIGPIPE, SIG_IGN)  // as the manager does (L01C4)
    defer { signal(SIGPIPE, previous) }
    #expect(ManagerLog.write("lost\n", to: fds[1]) == .dropped(EPIPE))
}

@Test func aManagerLogWriteToAFullDeviceIsDropped() throws {
    #if os(Linux)
    let fd = open("/dev/full", O_WRONLY)
    try #require(fd >= 0)
    defer { close(fd) }
    #expect(ManagerLog.write("lost\n", to: fd) == .dropped(ENOSPC))
    #endif
}
