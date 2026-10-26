import KoalaSystem
import Foundation

final class ManagerLock: @unchecked Sendable {
    private var descriptor: Int32

    init(url: URL, managerID: String, startedAt: String) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw StateStoreError.sqlite(code: errno, message: "open manager lock: \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let saved = errno
            close(descriptor)
            descriptor = -1
            if saved == EWOULDBLOCK { throw StateStoreError.managerAlreadyRunning }
            throw StateStoreError.sqlite(code: saved, message: "lock manager: \(String(cString: strerror(saved)))")
        }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFREG,
              information.st_uid == geteuid(), fchmod(descriptor, 0o600) == 0 else {
            let saved = errno
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
            throw StateStoreError.invalidInput("manager lock is not a private owned regular file (errno \(saved))")
        }
        var record = try JSONSerialization.data(withJSONObject: [
            "managerID": managerID, "pid": Int(getpid()), "startedAt": startedAt,
        ], options: [.sortedKeys])
        record.append(0x0a)
        guard ftruncate(descriptor, 0) == 0,
              writeAll(record),
              fsync(descriptor) == 0 else {
            let saved = errno
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
            throw StateStoreError.sqlite(code: saved, message: "write manager lock")
        }
    }

    deinit {
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let result = LibC.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                offset += result
            }
            return true
        }
    }
}
