import Foundation
import KoalaSystem
import Testing

/// A fresh directory under the system temporary directory, resolved through
/// any symlink (macOS's /var is /private/var) so paths compare as the kernel
/// reports them.
private func scratch() throws -> URL {
    // realpath, not resolvingSymlinksInPath(): Foundation drops a leading
    // /private, but on macOS a descriptor reports /private/var/... (L01D).
    let resolved = try #require(realpath(NSTemporaryDirectory(), nil))
    defer { free(resolved) }
    let base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    let directory = base.appendingPathComponent("koala-system-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

/// L01A: the API server's peer check reads the connecting process's IDs.
@Test func peerCredentialsReportThisProcess() throws {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0)
    defer { LibC.close(pair[0]); LibC.close(pair[1]) }
    let peer = try #require(peerCredentials(pair[0]))
    #expect(peer.uid == getuid())
    #expect(peer.gid == getgid())
}

@Test func peerCredentialsFailOnANonSocket() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    #expect(peerCredentials(descriptor) == nil)
}

/// L01A: share grants compare a descriptor's path with the requested one.
@Test func descriptorPathFollowsTheOpenDirectory() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let inner = directory.appendingPathComponent("inner")
    try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
    let descriptor = LibC.open(inner.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    #expect(descriptorPath(descriptor) == inner.path)
    let moved = directory.appendingPathComponent("moved")
    #expect(rename(inner.path, moved.path) == 0)
    #expect(descriptorPath(descriptor) == moved.path)
    #expect(descriptorPath(descriptor) != inner.path)
}

@Test func descriptorPathIsNilForAClosedDescriptor() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    LibC.close(descriptor)
    #expect(descriptorPath(descriptor) == nil)
}

/// L01A: the template cache is replaced by an atomic exchange.
@Test func exchangePathsSwapsTwoDirectories() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first"), second = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    try Data("one".utf8).write(to: first.appendingPathComponent("marker"))
    try Data("two".utf8).write(to: second.appendingPathComponent("marker"))
    #expect(exchangePaths(first.path, second.path) == 0)
    #expect(try String(contentsOf: first.appendingPathComponent("marker"), encoding: .utf8) == "two")
    #expect(try String(contentsOf: second.appendingPathComponent("marker"), encoding: .utf8) == "one")
}

@Test func exchangePathsWithAMissingPathChangesNothing() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let present = directory.appendingPathComponent("present")
    let missing = directory.appendingPathComponent("missing")
    try FileManager.default.createDirectory(at: present, withIntermediateDirectories: false)
    try Data("kept".utf8).write(to: present.appendingPathComponent("marker"))
    #expect(exchangePaths(present.path, missing.path) == -1)
    #expect(errno == ENOENT)
    #expect(try String(contentsOf: present.appendingPathComponent("marker"), encoding: .utf8) == "kept")
    #expect(!FileManager.default.fileExists(atPath: missing.path))
}

@Test func fullSyncFlushesARegularFile() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("data")
    let descriptor = LibC.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    let bytes: [UInt8] = Array("durable".utf8)
    #expect(bytes.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress, $0.count) } == bytes.count)
    #expect(fullSync(descriptor) == 0)
}

@Test func modificationSecondsMatchesTheFile() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    var status = stat()
    #expect(lstat(directory.path, &status) == 0)
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
    let modified = try #require(attributes[.modificationDate] as? Date)
    #expect(modificationSeconds(status) == Int(modified.timeIntervalSince1970.rounded(.down)))
}

/// L01A: macOS keeps the device value it recorded before Linux support.
@Test func deviceNumberKeepsTheRecordedValue() {
    #if canImport(Darwin)
    #expect(deviceNumber(dev_t(-1)) == UInt64(UInt32.max))
    #expect(deviceNumber(dev_t(0x0100_0004)) == 0x0100_0004)
    #else
    #expect(deviceNumber(dev_t(0x1_0000_0004)) == 0x1_0000_0004)
    #endif
}

/// L01A: transfer and broker parsers refuse a JSON boolean where a number is due.
@Test func booleanNumbersAreToldApartFromZeroAndOne() throws {
    let text = #"{"t":true,"f":false,"one":1,"zero":0,"big":12345678901,"frac":1.5}"#
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    for key in ["t", "f"] {
        #expect(isBooleanNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
    for key in ["one", "zero", "big", "frac"] {
        #expect(!isBooleanNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
    #expect(isBooleanNumber(NSNumber(value: false)))
    #expect(!isBooleanNumber(NSNumber(value: Int8(1))))
}

/// L01A: a file deleted and recreated with the same bytes is not the same file,
/// even where the host hands it the same inode number.
@Test func replacementStampTellsARecreatedFileApart() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("artifact")
    try Data("same".utf8).write(to: file)
    var before = stat()
    #expect(lstat(file.path, &before) == 0)
    try FileManager.default.removeItem(at: file)
    try Data("same".utf8).write(to: file)
    var after = stat()
    #expect(lstat(file.path, &after) == 0)
    #if canImport(Darwin)
    #expect(replacementStamp(after) == nil)
    #expect(before.st_ino != after.st_ino)
    #else
    let first = try #require(replacementStamp(before)), second = try #require(replacementStamp(after))
    #expect(before.st_ino != after.st_ino || first != second)
    #endif
}

/// L01B1: storage adopts a staged disk only where nothing is in the way.
@Test func renameNoReplaceMovesAndRefusesAnExistingDestination() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first")
    let second = directory.appendingPathComponent("second")
    let moved = directory.appendingPathComponent("moved")
    try Data("one".utf8).write(to: first)
    try Data("two".utf8).write(to: second)
    #expect(renameNoReplace(first.path, moved.path) == 0)
    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(try String(contentsOf: moved, encoding: .utf8) == "one")
    #expect(renameNoReplace(second.path, moved.path) == -1)
    #expect(errno == EEXIST)
    #expect(try String(contentsOf: second, encoding: .utf8) == "two")
    #expect(try String(contentsOf: moved, encoding: .utf8) == "one")
}

/// A mostly empty 8 MiB file with data at its start and end.
private func sparseSource(_ url: URL) throws -> [UInt8] {
    // APFS keeps a file of 16 MiB or less fully allocated, holes or not
    // (L01D, measured on macOS 26.4.1); 32 MiB leaves a margin.
    let size = 32 * 1024 * 1024
    let head = Array("head".utf8), tail = Array("tail".utf8)
    let descriptor = LibC.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    #expect(ftruncate(descriptor, off_t(size)) == 0)
    #expect(pwrite(descriptor, head, head.count, 0) == head.count)
    #expect(pwrite(descriptor, tail, tail.count, off_t(size - tail.count)) == tail.count)
    var expected = [UInt8](repeating: 0, count: size)
    expected.replaceSubrange(0..<head.count, with: head)
    expected.replaceSubrange((size - tail.count)..<size, with: tail)
    return expected
}

/// L01B1: a clone either succeeds with the same bytes or reports that the
/// file system cannot clone and leaves nothing behind, so storage falls back
/// to a sparse copy.
@Test func cloneFileClonesOrLeavesNoDestination() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    let expected = try sparseSource(source)
    let destination = directory.appendingPathComponent("clone")
    if cloneFile(source.path, destination.path) == 0 {
        #expect(try Data(contentsOf: destination) == Data(expected))
    } else {
        #expect(errno == ENOTSUP || errno == EXDEV, "errno \(errno)")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
    let input = LibC.open(source.path, O_RDONLY | O_CLOEXEC)
    let parent = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    defer { LibC.close(input); LibC.close(parent) }
    if cloneFile(input, intoDirectory: parent, named: "clone-at") == 0 {
        #expect(try Data(contentsOf: directory.appendingPathComponent("clone-at")) == Data(expected))
    } else {
        #expect(errno == ENOTSUP || errno == EXDEV, "errno \(errno)")
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("clone-at").path))
    }
}

/// L01B1: the fallback copy keeps the bytes and the holes.
@Test func sparseCopyKeepsBytesAndHoles() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    let expected = try sparseSource(source)
    var status = stat()
    // The source must have holes, or the copy's allocation proves nothing.
    #expect(stat(source.path, &status) == 0)
    #expect(Int64(status.st_blocks) * 512 < Int64(expected.count) / 2, "source allocated \(status.st_blocks * 512)")
    let copy = directory.appendingPathComponent("copy")
    #expect(sparseCopy(source.path, copy.path) == 0)
    #expect(try Data(contentsOf: copy) == Data(expected))
    #expect(stat(copy.path, &status) == 0)
    #expect(Int64(status.st_size) == Int64(expected.count))
    #expect(Int64(status.st_blocks) * 512 < Int64(expected.count) / 2, "allocated \(status.st_blocks * 512)")

    let input = LibC.open(source.path, O_RDONLY | O_CLOEXEC)
    let outputURL = directory.appendingPathComponent("copy-fd")
    let output = LibC.open(outputURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    #expect(input >= 0 && output >= 0)
    #expect(sparseCopy(input, output) == 0)
    LibC.close(input); LibC.close(output)
    #expect(try Data(contentsOf: outputURL) == Data(expected))
    #expect(stat(outputURL.path, &status) == 0)
    #expect(Int64(status.st_blocks) * 512 < Int64(expected.count) / 2, "allocated \(status.st_blocks * 512)")
}

/// L06A: a clone where the file system can, else (Linux only) a sparse copy;
/// either way the bytes and holes are kept, the mode is reported, and an
/// existing destination is never replaced.
@Test func cloneOrSparseCopyKeepsBytesAndHolesAndReportsMode() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    let expected = try sparseSource(source)
    let canClone = cloneFile(source.path, directory.appendingPathComponent("probe").path) == 0
    let destination = directory.appendingPathComponent("copy")
    let (result, mode) = cloneOrSparseCopy(source.path, destination.path)
    #if canImport(Darwin)
    #expect(result == 0 && mode == .clone)
    #else
    #expect(result == 0, "errno \(errno)")
    #expect(mode == (canClone ? .clone : .sparseCopy))
    #endif
    #expect(try Data(contentsOf: destination) == Data(expected))
    var status = stat()
    #expect(stat(destination.path, &status) == 0)
    #expect(Int64(status.st_blocks) * 512 < Int64(expected.count) / 2, "allocated \(status.st_blocks * 512)")

    // An existing destination is an error in both modes, never replaced.
    let existing = directory.appendingPathComponent("existing")
    try Data("keep".utf8).write(to: existing)
    #expect(cloneOrSparseCopy(source.path, existing.path).result != 0)
    #expect(try Data(contentsOf: existing) == Data("keep".utf8))
    // A missing source is an error, not a fallback.
    #expect(cloneOrSparseCopy(directory.appendingPathComponent("missing").path,
                              directory.appendingPathComponent("none").path).result != 0)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("none").path))
}

#if !canImport(Darwin)
/// L01B1: on Linux the copy is created owner-only and never replaces a file.
/// (Darwin's `copyfile` copies the source's mode and replaces; every caller
/// passes a fresh stage path and sets the mode itself.)
@Test func linuxSparseCopyIsOwnerOnlyAndExclusive() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    _ = try sparseSource(source)
    let copy = directory.appendingPathComponent("copy")
    #expect(sparseCopy(source.path, copy.path) == 0)
    var status = stat()
    #expect(stat(copy.path, &status) == 0)
    #expect(status.st_mode & 0o777 == 0o600)
    let existing = directory.appendingPathComponent("existing")
    try Data("keep".utf8).write(to: existing)
    #expect(sparseCopy(source.path, existing.path) == -1)
    #expect(errno == EEXIST)
    #expect(try String(contentsOf: existing, encoding: .utf8) == "keep")
}
#endif

/// L01B1: disk identity uses the birth time where the file system records it.
@Test func birthTimeIsRecentOrAbsent() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("file")
    try Data("x".utf8).write(to: file)
    let descriptor = LibC.open(file.path, O_RDONLY | O_CLOEXEC)
    #expect(descriptor >= 0)
    defer { LibC.close(descriptor) }
    var status = stat()
    #expect(fstat(descriptor, &status) == 0)
    if let born = birthTime(descriptor, status) {
        let now = Int(Date().timeIntervalSince1970)
        #expect(abs(born.seconds - now) < 3600, "born \(born.seconds), now \(now)")
        #expect((0..<1_000_000_000).contains(born.nanoseconds))
    }
    #if !canImport(Darwin)
    #expect(birthTime(-1, status) == nil)  // statx fails on a bad descriptor
    #endif
}

@Test func modificationTimeMatchesTheFile() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("file")
    try Data("x".utf8).write(to: file)
    let when = Date(timeIntervalSince1970: 1_700_000_000.25)
    try FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: file.path)
    var status = stat()
    #expect(stat(file.path, &status) == 0)
    let time = modificationTime(status)
    #expect(time.seconds == 1_700_000_000)
    #expect(abs(time.nanoseconds - 250_000_000) < 1_000)
}

/// L01B1: secrets typed at the terminal are wiped before release.
@Test func secureZeroClearsTheBuffer() {
    var bytes: [UInt8] = Array("secret".utf8)
    bytes.withUnsafeMutableBytes { secureZero($0.baseAddress!, $0.count) }
    #expect(bytes == [UInt8](repeating: 0, count: 6))
}

/// L01B1: the manager socket lives in the user's private runtime directory.
@Test func userRuntimeDirectoryIsAbsolute() throws {
    #if canImport(Darwin)
    let directory = try #require(userRuntimeDirectory())
    #expect(directory.hasPrefix("/"))
    #else
    let saved = getenv("XDG_RUNTIME_DIR").map { String(cString: $0) }
    defer {
        if let saved { setenv("XDG_RUNTIME_DIR", saved, 1) } else { unsetenv("XDG_RUNTIME_DIR") }
    }
    setenv("XDG_RUNTIME_DIR", "/run/user/4242", 1)
    #expect(userRuntimeDirectory() == "/run/user/4242")
    setenv("XDG_RUNTIME_DIR", "relative/dir", 1)
    #expect(userRuntimeDirectory() == nil)
    unsetenv("XDG_RUNTIME_DIR")
    #expect(userRuntimeDirectory() == nil)
    #endif
}

#if !canImport(Darwin)
private func instant(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

/// L01B1: Linux prints the same zone names as macOS (tz database names).
@Test func zoneAbbreviationsMatchTheTzDatabase() throws {
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
    #expect(zoneAbbreviation(tokyo, at: instant("2026-10-13T08:26:15Z")) == "JST")
    let newYork = try #require(TimeZone(identifier: "America/New_York"))
    #expect(zoneAbbreviation(newYork, at: instant("2026-10-13T08:26:15Z")) == "EDT")
    #expect(zoneAbbreviation(newYork, at: instant("2026-01-13T08:26:15Z")) == "EST")
    let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
    #expect(zoneAbbreviation(kolkata, at: instant("2026-10-13T08:26:15Z")) == "IST")
    // As on macOS: UTC is GMT, and a zone whose tz name is a number keeps the offset.
    #expect(zoneAbbreviation(TimeZone(identifier: "UTC")!, at: instant("2026-10-13T08:26:15Z")) == "GMT")
    let dubai = try #require(TimeZone(identifier: "Asia/Dubai"))
    #expect(tzdataAbbreviation("Asia/Dubai", at: instant("2026-10-13T08:26:15Z")) == "+04")
    #expect(zoneAbbreviation(dubai, at: instant("2026-10-13T08:26:15Z")) == "GMT+4")
}

/// L01B1: only plain zone names are read, and a bad file gives no name.
@Test func tzdataRefusesOddNamesAndMalformedFiles() throws {
    let now = Date()
    for name in ["", "/etc/passwd", "../etc/passwd", "Asia/../../etc/passwd", "Asia//Tokyo", "Asia/Tokyo\n", "No/Such_Zone"] {
        #expect(tzdataAbbreviation(name, at: now) == nil, "\(name)")
    }
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let real = try Data(contentsOf: URL(fileURLWithPath: "/usr/share/zoneinfo/America/New_York"))
    let cases: [(String, Data)] = [
        ("Empty", Data()),
        ("NotTZif", Data(repeating: 0x41, count: 200)),
        ("Truncated", real.prefix(real.count / 2)),
        ("HeaderOnly", real.prefix(44)),
    ]
    for (name, bytes) in cases {
        try bytes.write(to: directory.appendingPathComponent(name))
        #expect(tzdataAbbreviation(name, at: now, zoneinfo: directory.path) == nil, "\(name)")
    }
    try real.write(to: directory.appendingPathComponent("Copy"))
    #expect(tzdataAbbreviation("Copy", at: instant("2026-01-13T08:26:15Z"), zoneinfo: directory.path) == "EST")
    // Past the last listed transition, a rule with daylight time gives no name.
    #expect(tzdataAbbreviation("Copy", at: instant("2099-01-13T08:26:15Z"), zoneinfo: directory.path) == nil)
}
#endif

#if !canImport(Darwin)
/// Runs `script` with /bin/sh through `spawnInheritingOnly`; returns the
/// spawn result and what the child wrote to its stdout.
private func spawnShell(_ script: String, inherit: [Int32]) throws -> (result: Int32, output: String) {
    var pipeFDs: [Int32] = [-1, -1]
    #expect(pipe(&pipeFDs) == 0)  // no O_CLOEXEC: the read end must still not leak
    let null = LibC.open("/dev/null", O_RDWR | O_CLOEXEC)
    #expect(null >= 0)
    let words: [String] = ["/bin/sh", "-c", script]
    let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
    defer { for value in argv + envp where value != nil { free(value) } }
    var pid: pid_t = 0
    let result = spawnInheritingOnly(
        "/bin/sh", argv, envp, inherit: inherit, stdout: pipeFDs[1], stderr: null, pid: &pid)
    LibC.close(pipeFDs[1]); LibC.close(null)
    defer { LibC.close(pipeFDs[0]) }
    guard result == 0 else { return (result, "") }
    var output = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = LibC.read(pipeFDs[0], &buffer, buffer.count)
        if count <= 0 { break }
        output.append(contentsOf: buffer[0..<count])
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    return (result, String(decoding: output, as: UTF8.self))
}

/// L01B2: as POSIX_SPAWN_CLOEXEC_DEFAULT does on Darwin, the child gets only
/// 1, 2 and the listed descriptors, even ones the parent opened without
/// O_CLOEXEC, and a listed descriptor marked close-on-exec still arrives.
@Test func spawnPassesOnlyTheListedDescriptors() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("file")
    try Data("x".utf8).write(to: file)
    let leaked = LibC.open(file.path, O_RDONLY)                // no O_CLOEXEC
    let listed = LibC.open(file.path, O_RDONLY | O_CLOEXEC)    // close-on-exec, but listed
    #expect(leaked >= 3 && listed >= 3)
    defer { LibC.close(leaked); LibC.close(listed) }
    let run = try spawnShell("ls /proc/$$/fd", inherit: [listed])
    #expect(run.result == 0)
    let open = Set(run.output.split(separator: "\n").map(String.init))
    #expect(open == ["1", "2", String(listed)], "child descriptors: \(run.output)")
}

@Test func spawnReportsAMissingExecutable() {
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/nonexistent/koala-helper"), nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [nil]
    defer { free(argv[0]) }
    var pid: pid_t = 0
    #expect(spawnInheritingOnly("/nonexistent/koala-helper", argv, envp, inherit: [],
                                stdout: 1, stderr: 2, pid: &pid) == ENOENT)
    #expect(pid == 0)
}

@Test func spawnRefusesLowDuplicateOrUnterminatedLists() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    defer { LibC.close(descriptor) }
    #expect(try spawnShell("exit 0", inherit: [1]).result == EINVAL)
    #expect(try spawnShell("exit 0", inherit: [descriptor, descriptor]).result == EINVAL)
    var pid: pid_t = 0
    let unterminated: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/true")]
    defer { free(unterminated[0]) }
    #expect(spawnInheritingOnly("/bin/true", unterminated, [nil], inherit: [],
                                stdout: 1, stderr: 2, pid: &pid) == EINVAL)
}
#endif

/// L01B3: integer policy fields refuse JSON floats (`1.0`, `1e3`) on both hosts.
@Test func floatNumbersAreToldApartFromIntegers() throws {
    let text = #"{"one":1,"zero":0,"negativeZero":-0,"big":9007199254740993,"float":1.0,"half":1.5,"exponent":1e3,"small":2E-1,"negative":-1.0}"#
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    for key in ["one", "zero", "negativeZero", "big"] {
        #expect(!isFloatNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
    for key in ["float", "half", "exponent", "small", "negative"] {
        #expect(isFloatNumber(try #require(object[key] as? NSNumber)), "\(key)")
    }
}

#if !canImport(Darwin)
/// Runs `script` with bash (dash cannot redirect to a descriptor above 9)
/// through `spawnMapped`; returns the result.
private func spawnMappedShell(
    _ script: String, map: [(source: Int32, target: Int32)]
) -> (result: Int32, status: Int32) {
    let words: [String] = ["/bin/bash", "-c", script]
    let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
    defer { for value in argv + envp where value != nil { free(value) } }
    var pid: pid_t = 0
    let result = spawnMapped("/bin/bash", argv, envp, map: map, pid: &pid)
    guard result == 0 else { return (result, -1) }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    return (result, status)
}

private func contents(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

/// L01B4: as posix_spawn's adddup2 with POSIX_SPAWN_CLOEXEC_DEFAULT: the
/// child has exactly the targets, each the right file, and nothing else.
@Test func spawnMappedPlacesEachSourceAtItsTarget() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let listing = directory.appendingPathComponent("listing"), three = directory.appendingPathComponent("three")
    let a = LibC.open(listing.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    let b = LibC.open(three.path, O_WRONLY | O_CREAT, 0o600)      // no O_CLOEXEC
    let leaked = LibC.open(directory.path, O_RDONLY | O_DIRECTORY)  // no O_CLOEXEC, unmapped
    let null = LibC.open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { LibC.close(a); LibC.close(b); LibC.close(leaked); LibC.close(null) }
    let run = spawnMappedShell("ls /proc/$$/fd >&1; printf three >&3",
                               map: [(null, 0), (a, 1), (null, 2), (b, 3)])
    #expect(run.result == 0 && run.status == 0)
    #expect(Set(contents(listing).split(separator: "\n").map(String.init)) == ["0", "1", "2", "3"],
            "child descriptors: \(contents(listing))")
    #expect(contents(three) == "three")
}

/// L08D2: as many mappings as the cap (an image of 96 layers needs 197),
/// each at its target and nothing else open. The cap was 64 before.
@Test func spawnMappedTakesTheWholeCap() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let listing = directory.appendingPathComponent("listing"), top = directory.appendingPathComponent("top")
    let a = LibC.open(listing.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    let b = LibC.open(top.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    let null = LibC.open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { LibC.close(a); LibC.close(b); LibC.close(null) }
    let last = Int32(spawnMappingLimit) - 1
    var map: [(source: Int32, target: Int32)] = [(null, 0), (a, 1), (null, 2)]
    map += (3..<last).map { (source: null, target: $0) }
    map.append((b, last))
    #expect(map.count == 256)
    let run = spawnMappedShell("ls /proc/$$/fd >&1; printf top >&\(last)", map: map)
    #expect(run.result == 0 && run.status == 0)
    #expect(Set(contents(listing).split(separator: "\n").map(String.init)) == Set((0...last).map { "\($0)" }),
            "child descriptors: \(contents(listing))")
    #expect(contents(top) == "top")
}

/// Two sources that trade places both arrive (a source that is another
/// pair's target is never overwritten first).
@Test func spawnMappedSwapsWithoutClobbering() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first"), second = directory.appendingPathComponent("second")
    // Open two files, then swap their numbers in the child.
    let x = LibC.open(first.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    let y = LibC.open(second.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    defer { LibC.close(x); LibC.close(y) }
    #expect(x >= 3 && y >= 3)
    let run = spawnMappedShell("printf to-x >&\(y); printf to-y >&\(x)", map: [(x, y), (y, x)])
    #expect(run.result == 0 && run.status == 0)
    #expect(contents(first) == "to-x" && contents(second) == "to-y")
}

@Test func spawnMappedRefusesBadMaps() throws {
    let null = LibC.open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { LibC.close(null) }
    #expect(spawnMappedShell("exit 0", map: [(null, 3), (null, 3)]).result == EINVAL)
    #expect(spawnMappedShell("exit 0", map: [(null, -1)]).result == EINVAL)
    #expect(spawnMappedShell("exit 0", map: Array(repeating: (null, 3), count: 65)).result == EINVAL)
    // L08D2: one mapping over the cap, every target distinct.
    let over = (0...Int32(spawnMappingLimit)).map { (source: null, target: $0) }
    #expect(over.count == 257 && spawnMappedShell("exit 0", map: over).result == EINVAL)
    #expect(spawnMappedShell("exit 0", map: [(-1, 3)]).result == EINVAL)
    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/nonexistent/koala-net"), nil]
    defer { free(argv[0]) }
    #expect(spawnMapped("/nonexistent/koala-net", argv, [nil], map: [(null, 0)], pid: &pid) == ENOENT)
}
#endif

#if !canImport(Darwin)
/// L01C2: the worker's auth secret comes from the kernel's CSPRNG.
@Test func secureRandomFillsDistinctBuffers() {
    var first = [UInt8](repeating: 0, count: 32), second = [UInt8](repeating: 0, count: 32)
    #expect(first.withUnsafeMutableBytes { secureRandom($0) })
    #expect(second.withUnsafeMutableBytes { secureRandom($0) })
    #expect(first != second && first != [UInt8](repeating: 0, count: 32))
    var large = [UInt8](repeating: 0, count: 1 << 20)  // more than one getrandom call may return
    #expect(large.withUnsafeMutableBytes { secureRandom($0) })
    #expect(large.filter { $0 == 0 }.count < 1 << 14)
}
#endif

#if !canImport(Darwin)
/// L01C4: every Linux executable ignores SIGPIPE, so a write to a departed
/// reader fails with EPIPE instead of killing the process (this test process
/// would die here otherwise).
@Test func ignoreSigPipeTurnsABrokenPipeIntoEPIPE() {
    ignoreSigPipe()
    var ends: [Int32] = [-1, -1]
    #expect(pipe(&ends) == 0)
    LibC.close(ends[0])
    defer { LibC.close(ends[1]) }
    var byte: UInt8 = 1
    #expect(LibC.write(ends[1], &byte, 1) == -1)
    #expect(errno == EPIPE)
}
#endif
