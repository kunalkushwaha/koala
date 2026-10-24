import KoalaSystem
import Foundation
import KoalaCore

public struct ExtractorClient: Sendable {
    public let executable: URL
    public let workingDirectory: URL
    /// L04B2: on Linux the extractor starts confined (ExtractorConfinement).
    /// Tests that stand a script in for the extractor turn it off; the real
    /// extractor refuses to run unconfined either way.
    let confined: Bool
    /// L04B2: a syscall list replacing the learned one (learning only).
    let syscalls: [String]?
    /// L08F3: the extractor's `sha256:` identity; when set, the file is
    /// checked against it before each start (ExecutableIdentity).
    let identifier: String?

    public init(executable: URL, workingDirectory: URL, identifier: String? = nil) {
        self.init(executable: executable, workingDirectory: workingDirectory, confined: true, syscalls: nil,
                  identifier: identifier)
    }

    @_spi(Testing) public init(executable: URL, workingDirectory: URL, confined: Bool, syscalls: [String]? = nil,
                               identifier: String? = nil) {
        self.executable = executable; self.workingDirectory = workingDirectory
        self.confined = confined; self.syscalls = syscalls; self.identifier = identifier
    }

    public func run(
        plan: ExtractionPlan, descriptors: [Int32],
        inspectOnly: Bool = false
    ) async throws -> ExtractionReport {
        let executable = executable, workingDirectory = workingDirectory
        let confined = confined, syscalls = syscalls
        if let identifier {
            do { try ExecutableIdentity.verify(path: executable.path, identifier: identifier) } catch {
                let reason = "koala-image-extractor does not match its installed identity (\(error))"
                FileHandle.standardError.write(Data("[koala-manager] refused to start: \(reason)\n".utf8))
                throw ImageError.extractorFailed(reason)
            }
        }
        let worker = Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(
                at: workingDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let planFile = try Self.temporaryFile(in: workingDirectory, prefix: "plan")
            let resultFile = try Self.temporaryFile(in: workingDirectory, prefix: "result")
            defer { close(planFile); close(resultFile) }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try Self.writeAll(try encoder.encode(plan), to: planFile)
            guard lseek(planFile, 0, SEEK_SET) >= 0 else {
                throw ImageError.filesystem("rewind extraction plan")
            }
            let null = open("/dev/null", O_RDWR)
            guard null >= 0 else { throw ImageError.filesystem("open /dev/null") }
            defer { close(null) }
            let status = try Self.spawn(
                executable: executable,
                arguments: [inspectOnly ? "inspect" : "run", String(planFile), String(resultFile)],
                descriptors: descriptors + [planFile, resultFile],
                stdout: null, stderr: null, timeoutSeconds: plan.limits.timeoutSeconds,
                confined: confined, syscalls: syscalls,
                output: plan.outputDescriptor >= 0 ? descriptorPath(plan.outputDescriptor) : nil)
            guard lseek(resultFile, 0, SEEK_SET) >= 0 else {
                throw ImageError.filesystem("rewind extraction result")
            }
            let envelope = (try? Self.readAll(resultFile, maximum: 1024 * 1024))
                .flatMap { try? JSONDecoder().decode(ExtractorEnvelope.self, from: $0) }
            return try Self.outcome(status: status, envelope: envelope)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    struct ExtractorEnvelope: Decodable {
        struct Failure: Decodable { let errorCode: String; let message: String }
        let report: ExtractionReport?
        let failure: Failure?
    }

    /// S04A2B1: the exit status decides first. Only a normal exit 0 with a
    /// report succeeds, and only a normal exit 1 with a failure is the
    /// helper's decision about the image. Anything else (a signal, another
    /// status, no or unreadable result, or the helper's own `INTERNAL`) is
    /// the helper failing, never the image's fault.
    static func outcome(status: Int32, envelope: ExtractorEnvelope?) throws -> ExtractionReport {
        let signal = status & 0x7f, code = (status >> 8) & 0xff
        if signal == 0, code == 0, let report = envelope?.report { return report }
        if signal == 0, code == 1, let failure = envelope?.failure {
            switch failure.errorCode {
            case "RESOURCE_EXHAUSTED": throw ImageError.expansionLimit
            case "PREPARATION_TIMEOUT": throw ImageError.preparationTimeout
            // Its text reaches the user's reason: bounded.
            case "INTERNAL": throw ImageError.extractorFailed(String(failure.message.prefix(200)))
            default: throw ImageError.extractionRejected(failure.message)
            }
        }
        if signal != 0 { throw ImageError.extractorFailed("signal \(signal)") }
        if code != 0 { throw ImageError.extractorFailed("exit status \(code)") }
        throw ImageError.extractorFailed("no result")
    }

    private static func spawn(
        executable: URL, arguments: [String],
        descriptors: [Int32], stdout: Int32, stderr: Int32, timeoutSeconds: Int,
        confined: Bool = true, syscalls: [String]? = nil, output: String? = nil
    ) throws -> Int32 {
#if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw ImageError.filesystem("initialize spawn actions")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw ImageError.filesystem("initialize spawn attributes")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            throw ImageError.filesystem("set close-on-exec spawn policy")
        }
        for descriptor in Set(descriptors) {
            guard posix_spawn_file_actions_addinherit_np(&actions, descriptor) == 0 else {
                throw ImageError.filesystem("inherit extractor descriptor")
            }
        }
        guard posix_spawn_file_actions_adddup2(&actions, stdout, 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, 2) == 0 else {
            throw ImageError.filesystem("map extractor diagnostics")
        }
#endif
        var argv = ([executable.path] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { for value in argv where value != nil { free(value) } }
        var environment = [strdup("PATH=/usr/bin:/bin"), strdup("LC_ALL=en_US.UTF-8")]
#if KOALA_FAULT_POINTS
        // S04A2B1: the sandboxed helper reads no file; it is handed its point.
        let armed = FaultPoints.armedForChild(prefix: "extractor.")
        if let armed { environment.append(strdup("KOALA_FAULT_POINT=" + armed.point)) }
#endif
        environment.append(nil)
        defer { for value in environment where value != nil { free(value) } }
        var pid: pid_t = 0
#if canImport(Darwin)
        let spawned = posix_spawn(
            &pid, executable.path, &actions, &attributes, &argv, &environment)
#else
        // L01B2: the same descriptor policy as POSIX_SPAWN_CLOEXEC_DEFAULT
        // plus addinherit_np: only the listed descriptors and 1, 2.
        let inherited = Array(Set(descriptors))
        let spawned: Int32
        if confined {
            // L04B2: started confined, or not at all.
            let map = [(source: stdout, target: Int32(1)), (source: stderr, target: Int32(2))]
                + inherited.map { (source: $0, target: $0) }
            var profile = syscalls.map { ExtractorConfinement.profile(executable: executable.path, output: output, syscalls: $0) }
                ?? ExtractorConfinement.profile(executable: executable.path, output: output)
            // L09F3: its own namespaces and a private /proc where the host allows them.
            profile.namespaces = Namespaces.available ? .privateProc : .none
            spawned = spawnConfined(executable.path, argv, environment, map: map, confinement: profile, pid: &pid)
            if spawned == ENOSYS {
                throw ImageError.filesystem("spawn extractor: this kernel cannot confine it (Landlock ABI 6, kernel 6.12+, is required)")
            }
        } else {
            spawned = spawnInheritingOnly(
                executable.path, argv, environment, inherit: inherited,
                stdout: stdout, stderr: stderr, pid: &pid)
        }
#endif
        guard spawned == 0 else { throw ImageError.filesystem("spawn extractor") }
        FaultPoints.hit("image.extracting")
        var status: Int32 = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0, timeoutSeconds)))
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
#if KOALA_FAULT_POINTS
                if let armed { FaultPoints.childExited(armed, pid: pid, status: status) }
#endif
                return status
            }
            if result < 0, errno != EINTR {
                throw ImageError.filesystem("wait for extractor")
            }
            if Task.isCancelled {
                terminateAndReap(pid)
                throw CancellationError()
            }
            if ContinuousClock.now >= deadline {
                terminateAndReap(pid)
                throw ImageError.preparationTimeout
            }
            usleep(10_000)
        }
    }

    private static func terminateAndReap(_ pid: pid_t) {
        _ = kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }

    private static func temporaryFile(in directory: URL, prefix: String) throws -> Int32 {
        let url = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased())")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ImageError.filesystem("create helper channel") }
        guard unlink(url.path) == 0 else { close(descriptor); throw ImageError.filesystem("unlink helper channel") }
        return descriptor
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw ImageError.filesystem("write helper channel") }
                offset += count
            }
        }
    }

    private static func readAll(_ descriptor: Int32, maximum: Int) throws -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count == 0 { return data }
            guard count > 0, data.count + count <= maximum else {
                throw ImageError.responseTooLarge
            }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}
