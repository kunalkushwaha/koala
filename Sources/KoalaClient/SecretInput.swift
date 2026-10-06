import Darwin
import Foundation

/// W09A3: reads a registry password or secret value from stdin or from a
/// no-echo prompt on the controlling terminal; never from argv. At most
/// 64 KiB is accepted. Callers zero the returned buffer with `wipe`.
public enum SecretInput {
    public static let maximumBytes = 64 << 10

    public enum Failure: Error, Equatable, Sendable {
        case empty
        case tooLarge
        case noTerminal
        case interrupted
        case io(String)
    }

    /// Reads everything from `descriptor`, refusing more than the bound.
    public static func read(descriptor: Int32) throws -> [UInt8] {
        var value = [UInt8]()
        value.reserveCapacity(maximumBytes) // no reallocation leaves unzeroed copies
        var chunk = [UInt8](repeating: 0, count: 4096)
        defer { wipe(&chunk) }
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                wipe(&value)
                throw Failure.io("cannot read stdin")
            }
            if count == 0 { break }
            guard value.count + count <= maximumBytes else {
                wipe(&value)
                throw Failure.tooLarge
            }
            value.append(contentsOf: chunk[..<count])
        }
        return value
    }

    /// Drops one trailing `\n` or `\r\n`: a typed line or a piped `echo`.
    public static func trimLine(_ value: inout [UInt8]) {
        if value.last == 0x0a {
            value[value.count - 1] = 0
            value.removeLast()
            if value.last == 0x0d { value[value.count - 1] = 0; value.removeLast() }
        }
    }

    /// Prompts on `/dev/tty` with echo off and reads one line. Echo is
    /// restored on every path; `cancelled` is polled so Ctrl-C ends the prompt.
    public static func prompt(_ text: String, cancelled: @Sendable () -> Bool) throws -> [UInt8] {
        let tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard tty >= 0 else { throw Failure.noTerminal }
        defer { close(tty) }
        var saved = termios()
        guard tcgetattr(tty, &saved) == 0 else { throw Failure.noTerminal }
        var quiet = saved
        quiet.c_lflag &= ~tcflag_t(ECHO | ECHONL)
        guard tcsetattr(tty, TCSAFLUSH, &quiet) == 0 else { throw Failure.noTerminal }
        defer {
            _ = tcsetattr(tty, TCSAFLUSH, &saved)
            _ = "\n".withCString { Darwin.write(tty, $0, 1) }
        }
        _ = text.withCString { Darwin.write(tty, $0, strlen($0)) }
        var value = [UInt8]()
        value.reserveCapacity(maximumBytes)
        var byte: UInt8 = 0
        while true {
            var poller = pollfd(fd: tty, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 100)
            if cancelled() { wipe(&value); throw Failure.interrupted }
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { continue }
            let count = Darwin.read(tty, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 || byte == 0x0a { break }
            guard value.count < maximumBytes else { wipe(&value); byte = 0; throw Failure.tooLarge }
            value.append(byte)
        }
        byte = 0
        if value.last == 0x0d { value[value.count - 1] = 0; value.removeLast() }
        return value
    }

    /// Overwrites the bytes before releasing them.
    public static func wipe(_ value: inout [UInt8]) {
        value.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        value.removeAll()
    }
}
