import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// C39 (#415): writes to a terminal, a file or a pipe without trapping.
/// `FileHandle.write(_:)` traps on any error, and on Linux the CLI ignores
/// SIGPIPE (L01C4), so a reader that went away (`koala list | head`) was a
/// crash with a stack trace. This loops over `write(2)`, retries an
/// interrupted or would-block write, and reports a closed reader.
public enum OutputWriter {
    public enum Outcome: Equatable {
        case written
        /// The reader is gone (EPIPE).
        case closed
        case failed(Int32)
    }

    public static func write(_ data: Data, to descriptor: Int32) -> Outcome {
        data.withUnsafeBytes { buffer -> Outcome in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return .written }
            var offset = 0
            while offset < buffer.count {
                #if canImport(Darwin)
                let count = Darwin.write(descriptor, base + offset, buffer.count - offset)
                #else
                let count = Glibc.write(descriptor, base + offset, buffer.count - offset)
                #endif
                if count > 0 { offset += count; continue }
                let error = count < 0 ? errno : EIO
                if error == EINTR { continue }
                if error == EAGAIN || error == EWOULDBLOCK { usleep(1_000); continue }
                return error == EPIPE ? .closed : .failed(error)
            }
            return .written
        }
    }
}
