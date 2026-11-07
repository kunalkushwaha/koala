import Foundation
import Testing
@testable import KoalaClient
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// C39 (#415): a reader that went away is reported, not a trap; a large write
// to a pipe arrives whole.

private func pipePair() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
    return (fds[0], fds[1])
}

@Test func aClosedReaderIsReportedNotATrap() throws {
    // As the CLI does on Linux (L01C4); without it the write would end the test.
    let previous = signal(SIGPIPE, SIG_IGN)
    defer { signal(SIGPIPE, previous) }
    let (reader, writer) = try pipePair()
    close(reader)
    defer { close(writer) }
    #expect(OutputWriter.write(Data("koala\n".utf8), to: writer) == .closed)
}

@Test func aLargeWriteArrivesWhole() async throws {
    let (reader, writer) = try pipePair()
    let size = 1 << 20  // larger than a pipe's buffer, so it takes many writes
    let payload = Data((0..<size).map { UInt8($0 % 251) })
    let received = Task.detached { () -> Data in
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(reader, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        close(reader)
        return data
    }
    #expect(OutputWriter.write(payload, to: writer) == .written)
    close(writer)
    #expect(await received.value == payload)
}

@Test func nothingToWriteIsDone() {
    #expect(OutputWriter.write(Data(), to: -1) == .written)
}

@Test func aBadDescriptorIsAFailure() {
    #expect(OutputWriter.write(Data("x".utf8), to: -1) == .failed(EBADF))
}
