// L10G: without XDG_RUNTIME_DIR, the runtime directory is the user's own
// /run/user/UID when it is theirs alone, and otherwise none (the caller then
// uses its temporary directory); never a directory someone else owns.
#if os(Linux)
import Foundation
import Glibc
import KoalaSystem
import Testing

@Test func withoutXDGRuntimeDirTheUsersOwnRunDirectoryOrNone() {
    let saved = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"]
    defer { if let saved { setenv("XDG_RUNTIME_DIR", saved, 1) } }
    setenv("XDG_RUNTIME_DIR", "/somewhere", 1)
    #expect(userRuntimeDirectory() == "/somewhere")
    unsetenv("XDG_RUNTIME_DIR")
    let candidate = "/run/user/\(getuid())"
    var info = stat()
    let usable = lstat(candidate, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
        && info.st_mode & 0o077 == 0
    #expect(userRuntimeDirectory() == (usable ? candidate : nil))
}
#endif
