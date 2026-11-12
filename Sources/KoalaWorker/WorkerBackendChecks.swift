// L07A: the worker backend's checks and guest conventions that do not
// depend on the hypervisor, moved from ContainerizationVZBackend (L01C1) so
// the VZ backend and the Cloud Hypervisor backend (L07D) enforce the same
// rules, and their tests run on both hosts: the launch-plan preflight, share
// identity, volume destinations, the execution configuration that keeps
// secrets out of argv, and the guest's result format.
import Containerization
import Foundation
import KoalaSystem
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum WorkerBackendChecks {
    /// The guest's resolver: Koala's network gateway.
    static let guestDNS = DNS(nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:2"])
    /// C15A: a lean guest's resolver file, as containerization's
    /// `configureDns` wrote it before.
    @_spi(Testing) public static let leanResolver = guestDNS.resolvConf

    /// C15A: `koala_ensure TEXT FILE` makes FILE hold exactly TEXT, writing
    /// only when it doesn't. An atomic write needs a new file, which a full
    /// disk can't take, so other text is rewritten in place (its blocks
    /// reused), and only a symlink or a missing file is replaced. `$B` runs
    /// busybox. C54: a regular file not already `0644` is made `0644`, since an
    /// image's own file may be `0700` and every user's resolver reads it. A
    /// file already `0644` isn't touched: on the overlay root, a `chmod` of a
    /// file still in the image's layer copies it up, which a full disk can't
    /// take.
    @_spi(Testing) public static let ensureFileFunction =
        "koala_ensure() { if [ -L \"$2\" ] || [ ! -e \"$2\" ]; then " +
        "$B rm -f \"$2\"; printf '%s' \"$1\" >\"$2\"; " +
        "elif [ \"$($B cat \"$2\"; printf x)\" != \"${1}x\" ]; then printf '%s' \"$1\" >\"$2\"; fi; " +
        "if [ -f \"$2\" ] && [ -z \"$($B find \"$2\" -prune -perm 0644)\" ]; then $B chmod 0644 \"$2\"; fi; }"

    /// C15A: a lean guest's resolver file (`$1`, when it has a network) and
    /// hostname (`$2`), which containerization wrote atomically at every
    /// boot. The hostname is set first; its file, which changes every boot,
    /// is best effort. C33: an image built `FROM scratch` has no `/etc`; it
    /// is made first, in the container's writable layer.
    static func leanGuestFilesScript(resolver: Bool) -> String {
        "$B mkdir -p /etc; " + ensureFileFunction + "; " + (resolver ? "koala_ensure \"$1\" /etc/resolv.conf; " : "") +
            "$B hostname \"$2\"; koala_ensure \"$2\" /etc/hostname || true"
    }

    @_spi(Testing) public static let shellReadScript =
        "exec < \"$1\" || exit 1; " +
        "while IFS= read -r line; do printf '%s\\n' \"$line\"; done; " +
        "[ -z \"$line\" ] || printf '%s' \"$line\""

    static func transferAgentCommand(
        profile: WorkerProfile, controlFilesystemMounted: Bool
    ) -> [String] {
        switch profile {
        case .lean:
            return [controlFilesystemMounted
                ? "/run/koala-control/usr/local/sbin/koala-transfer"
                : "/usr/local/sbin/koala-transfer"]
        case .full:
            return ["/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-transfer"]
        }
    }


    static func validatePlanFiles(_ plan: WorkerLaunchPlan) throws {
        let volumes = plan.volumeFilesystems ?? []
        let shares = plan.shareDirectories ?? []
        let expectedSchema = !shares.isEmpty ? 4 : volumes.isEmpty ? 2 : 3
        guard plan.schemaVersion == expectedSchema,
              volumes.count <= 32, shares.count <= 32, (1...32).contains(plan.cpuCount),
              (256...262_144).contains(plan.memoryMiB),
              (1...300).contains(plan.bootTimeoutSeconds) else {
            throw WorkerError.invalidPlan("resource limits")
        }
        guard (plan.controlFilesystemPath == nil)
                == (plan.controlFilesystemIdentity == nil),
              plan.controlFilesystemPath == nil || plan.profile == .lean else {
            throw WorkerError.invalidPlan("control filesystem")
        }
        var files = [
            (plan.kernelPath, plan.kernelIdentity),
            (plan.initialFilesystemPath, plan.initialFilesystemIdentity),
            (plan.rootFilesystemPath, plan.rootFilesystemIdentity),
            (plan.writableFilesystemPath, plan.writableFilesystemIdentity),
        ]
        if let path = plan.controlFilesystemPath,
           let identity = plan.controlFilesystemIdentity {
            files.append((path, identity))
        }
        files.append(contentsOf: volumes.map { ($0.path, $0.identity) })
        let paths = files.map(\.0)
        let fileIdentities = files.map { "\($0.1.device):\($0.1.inode)" }
        guard Set(paths).count == paths.count,
              Set(fileIdentities).count == fileIdentities.count else {
            throw WorkerError.invalidPlan("duplicate disk role")
        }
        for (path, identity) in files {
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardizedFileURL.path == path else {
                throw WorkerError.invalidPlan("noncanonical path")
            }
            var value = stat()
            guard lstat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
                  value.st_uid == geteuid(), value.st_mode & 0o022 == 0,
                  UInt64(value.st_dev) == identity.device,
                  UInt64(value.st_ino) == identity.inode,
                  Int64(value.st_size) == identity.sizeBytes,
                  // L07A: Linux reuses a freed inode number at once.
                  identity.changeNanoseconds == nil || replacementStamp(value) == identity.changeNanoseconds else {
                throw WorkerError.invalidPlan("unsafe artifact")
            }
        }
        let volumeDestinations = volumes.map(\.destination)
        let shareDestinations = shares.map(\.destination)
        guard volumeDestinations == volumeDestinations.sorted(),
              shareDestinations == shareDestinations.sorted(),
              (volumeDestinations + shareDestinations).allSatisfy(Self.validVolumeDestination) else {
            throw WorkerError.invalidPlan("volume destination")
        }
        for share in shares { try Self.verifyShare(share) }
        let destinations = volumeDestinations + shareDestinations
        for index in destinations.indices {
            for other in destinations.indices where other < index {
                guard !Self.pathsOverlap(destinations[index], destinations[other]) else {
                    throw WorkerError.invalidPlan("overlapping volume destination")
                }
            }
        }
    }

    /// Reopens a share without following links and requires the exact
    /// canonical path and identity the manager authorized. L07A: the path is
    /// the descriptor's own (`F_GETPATH` on Darwin, `/proc/self/fd` on Linux).
    @_spi(Testing) public static func verifyShare(_ share: WorkerShareDirectory) throws {
        let descriptor = open(share.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkerError.invalidPlan("share source") }
        defer { close(descriptor) }
        var status = stat()
        guard descriptorPath(descriptor) == share.path,
              fstat(descriptor, &status) == 0,
              deviceNumber(status.st_dev) == share.device,
              UInt64(status.st_ino) == share.inode else {
            throw WorkerError.invalidPlan("share identity")
        }
    }

    /// The path the kernel holds for an open descriptor.
    static func descriptorPath(_ descriptor: Int32) -> String? {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
        #else
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink("/proc/self/fd/\(descriptor)", &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #endif
    }

    /// `st_dev` as the manager records it (Darwin's is a signed 32-bit value).
    static func deviceNumber(_ device: dev_t) -> UInt64 {
        #if canImport(Darwin)
        UInt64(UInt32(bitPattern: device))
        #else
        UInt64(device)
        #endif
    }

    static func validVolumeDestination(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", !path.hasSuffix("/"),
              !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.first == "",
              components.dropFirst().allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { return false }
        let reserved = [
            "/proc", "/sys", "/dev", "/run/koala-control",
            "/var/lib/koala/executions", "/mnt/koala-host",
        ]
        return !reserved.contains { pathsOverlap(path, $0) }
    }

    @_spi(Testing) public static func volumeMountDestination(
        profile: WorkerProfile, destination: String
    ) -> String {
        profile == .full ? "/host" + destination : destination
    }

    static func pathsOverlap(_ first: String, _ second: String) -> Bool {
        first == second || first.hasPrefix(second + "/") || second.hasPrefix(first + "/")
    }

    static func executionConfiguration(
        executionID: String, profile: WorkerProfile, spec: WorkerExecutionSpec,
        controlFilesystemMounted: Bool = false,
        secretEnvironment: [(String, String)] = [],
        stdin: (any ReaderStream)? = nil, stdout: (any Writer)? = nil,
        stderr: (any Writer)? = nil
    ) throws -> LinuxProcessConfiguration {
        guard UUID(uuidString: executionID)?.uuidString.lowercased() == executionID,
              !spec.terminal || stderr == nil else {
            throw WorkerError.invalidPlan("execution wrapper identity or terminal IO")
        }
        let user = try numericUser(spec.user)
        let environment = spec.environment.keys.sorted().map {
            "\($0)=\(spec.environment[$0]!)"
        }
        let payload = [
            executionID, String(user.uid), String(user.gid), spec.cwd ?? "/",
            String(environment.count), String(spec.argv.count),
        ] + environment + spec.argv
        let arguments: [String]
        switch profile {
        case .lean:
            let helper = controlFilesystemMounted
                ? "/run/koala-control/usr/local/sbin/koala-exec-status"
                : "/usr/local/sbin/koala-exec-status"
            arguments = [helper, "run"] + payload
        case .full:
            // The broker runs the wrapper in systemd's PID, IPC, UTS and cgroup
            // namespaces, joined to this control container's mount namespace
            // and `/host` root so volumes and shares stay visible (W01D).
            arguments = [
                "/bin/busybox", "chroot", "/host",
                "/usr/local/sbin/koala-host-exec", "client-v4", spec.terminal ? "1" : "0",
            ] + payload
        }
        // Secret values reach the guest helper's own environment, never its
        // argv; the helper applies the named variables after the request's.
        var variables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        if !secretEnvironment.isEmpty {
            variables += secretEnvironment.map { "\($0.0)=\($0.1)" }
            variables.append("KOALA_SECRET_VARIABLES="
                + secretEnvironment.map(\.0).joined(separator: ","))
        }
        return LinuxProcessConfiguration(
            arguments: arguments,
            environmentVariables: variables,
            workingDirectory: "/", user: .init(),
            capabilities: .defaultOCICapabilities, terminal: spec.terminal,
            stdin: stdin, stdout: stdout, stderr: stderr)
    }

    /// C24 (#276): an execution's finish time, never before its start. The
    /// guest's exit time and the host's start time come from two clocks, and
    /// a command can exit before the start call returns; the start time then
    /// stands for both.
    static func exitTime(exitedAt: Date, startedAt: String?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let startedAt, let started = formatter.date(from: startedAt), exitedAt < started else {
            return formatter.string(from: exitedAt)
        }
        return startedAt
    }

    static func parseGuestResult(
        _ data: Data, observedAt: String
    ) throws -> GuestExecutionObservation {
        guard data.count <= 4096, let value = String(data: data, encoding: .utf8),
              value.last == "\n" else {
            throw WorkerError.backend("invalid guest execution result")
        }
        let fields = value.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "v1", let code = Int32(fields[2]) else {
            throw WorkerError.backend("invalid guest execution result")
        }
        switch fields[1] {
        case "exit" where (0...255).contains(code):
            return .exited(code: code, observedAt: observedAt)
        case "signal" where (1...64).contains(code):
            return .signaled(signal: code, observedAt: observedAt)
        case "start_failed" where code > 0:
            return .startFailed(observedAt: observedAt, errno: code)
        default:
            throw WorkerError.backend("invalid guest execution result")
        }
    }


    static func isTerminal(_ observation: GuestExecutionObservation) -> Bool {
        switch observation {
        case .exited, .signaled, .startFailed: true
        case .unknown, .running: false
        }
    }


    /// The full profile's kernel arguments, after the lean ones less `ro` and
    /// `init=`: systemd as init on a writable root. C23 (#284): no getty
    /// generator, whose serial getty waits 90 s for a device this guest's
    /// systemd, without udev, never sees (it was skipped while the image's
    /// /.dockerenv made systemd take the guest for a container).
    static let fullKernelArguments = [
        "rw", "init=/sbin/init", "systemd.unified_cgroup_hierarchy=1",
        "systemd.legacy_systemd_cgroup_controller=0", "systemd.getty_auto=0",
    ]

    /// R05B2: the guest protocol minor (of major 1) from which a runtime has
    /// `/sbin/koala-init`, which sets the boot disks' readahead and then runs
    /// the real init.
    static let koalaInitProtocolMinor = 1

    /// The kernel command line for a profile: the full profile's arguments
    /// (`fullKernelArguments`, after the lean ones less `ro` and `init=`);
    /// and, when the runtime has `koala-init`, `init=/sbin/koala-init` with
    /// the real init passed after `--`, last (the kernel gives what follows
    /// `--` to init as its arguments). A lean line without `koala-init` is
    /// returned unchanged; a line already holding `--` or no `init=` keeps
    /// its init.
    static func kernelCommandLine(_ line: String?, full: Bool, koalaInit: Bool) -> String? {
        guard full || koalaInit else { return line }
        var tokens = (line ?? "").split(separator: " ").map(String.init)
        if full {
            tokens.removeAll { $0 == "ro" || $0.hasPrefix("init=") }
            tokens += fullKernelArguments
        }
        if koalaInit, !tokens.contains("--"),
           let index = tokens.lastIndex(where: { $0.hasPrefix("init=") }) {
            let realInit = String(tokens[index].dropFirst("init=".count))
            if !realInit.isEmpty, realInit != "/sbin/koala-init" {
                tokens[index] = "init=/sbin/koala-init"
                tokens += ["--", realInit]
            }
        }
        return tokens.joined(separator: " ")
    }

    /// C23 (#284): the full profile's stop request. The guest syncs first, as
    /// a guard; systemd's shutdown syncs again.
    static let fullShutdownCommand = "sync; systemctl poweroff"

    /// C21 (#282): the full profile's readiness, run in the guest's systemd
    /// namespaces. A boot that ended `degraded` is ready unless Koala is
    /// involved: one of Koala's units failed, or Docker's socket is missing.
    /// Exit 0 is ready (`degraded: UNITS` names the failed units that aren't
    /// Koala's); any other exit prints why. Every guest value is bounded here.
    /// `KOALA_READINESS_ROOT` is for tests only; it is unset in the guest.
    @_spi(Testing) public static let fullReadinessScript = """
        R=${KOALA_READINESS_ROOT:-}
        state=$(systemctl is-system-running --wait 2>/dev/null)
        case "$state" in
          running|degraded) ;;
          *) echo "the guest's system state is $(printf '%s' "${state:-unknown}" | head -c 64)"; exit 3 ;;
        esac
        for unit in koala-host-exec.service koala-guest-agent.service koala-network.service; do
          if systemctl is-failed --quiet "$unit"; then
            result=$(systemctl show -p Result --value "$unit" 2>/dev/null | head -c 64)
            lines=$(journalctl -b -u "$unit" -n 3 -o cat --no-pager 2>/dev/null | tr '\n' ' ' | head -c 400)
            # C23: a unit that failed before journald started is logged through
            # the kernel's log, without the unit field `-u` matches.
            [ -n "$lines" ] || lines=$(journalctl -b -o cat --no-pager 2>/dev/null | grep -F "$unit" |
              tail -n 3 | tr '\n' ' ' | head -c 400)
            echo "Koala's guest unit $unit failed (${result:-unknown}): $lines"
            exit 4
          fi
        done
        if ! test -S "$R/run/docker.sock"; then
          docker=$(systemctl is-active docker.service 2>/dev/null | head -c 32)
          echo "Docker's socket /run/docker.sock is missing (docker.service ${docker:-unknown})"
          exit 5
        fi
        # C23 (#284): an image built by `docker export` holds /.dockerenv, and
        # systemd then skips its shutdown sync as a container's would.
        rm -f "$R/.dockerenv"
        marker=$R/var/lib/koala/runtime-persistence-v1
        if ! { mkdir -p "$R/var/lib/koala" && { test -f "$marker" || printf koala-runtime-persistence-v1 >"$marker"; } &&
               grep -qx koala-runtime-persistence-v1 "$marker" && sync; }; then
          echo "the guest's persistence marker $marker can't be written or read"
          exit 6
        fi
        if [ "$state" = degraded ]; then
          units=$(systemctl list-units --failed --plain --no-legend --no-pager 2>/dev/null |
            awk '{print $1}' | tr '\n' ' ' | head -c 400)
          echo "degraded: ${units:-unknown}"
        fi
        """

    /// C21: what the full readiness check's exit and output mean.
    @_spi(Testing) public enum FullReadiness: Equatable, Sendable {
        /// Ready; `degradedUnits` names the failed units that aren't Koala's.
        case ready(degradedUnits: String?)
        case notReady(reason: String)
    }

    @_spi(Testing) public static func fullReadiness(exitCode: Int32, output: Data) -> FullReadiness {
        let text = String(decoding: output, as: UTF8.self)
            .unicodeScalars.map { $0.properties.generalCategory == .control ? " " : String($0) }.joined()
            .trimmingCharacters(in: .whitespaces)
        var bounded = text
        while bounded.utf8.count > 900 { bounded.removeLast() }
        if exitCode == 0 {
            guard bounded.hasPrefix("degraded:") else { return .ready(degradedUnits: nil) }
            let units = bounded.dropFirst("degraded:".count).trimmingCharacters(in: .whitespaces)
            return .ready(degradedUnits: units.isEmpty ? "unknown" : units)
        }
        guard bounded.isEmpty else { return .notReady(reason: bounded) }
        // koala-host-exec's client exits 69 when its socket refuses.
        return .notReady(reason: exitCode == 69
            ? "Koala's guest unit koala-host-exec.service isn't answering"
            : "the guest's readiness check exited \(exitCode) without a reason")
    }

    static func numericUser(_ value: String?) throws -> (uid: UInt32, gid: UInt32) {
        guard let value, !value.isEmpty else { return (0, 0) }
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let uid = UInt32(fields[0]),
              let gid = fields.count == 2 ? UInt32(fields[1]) : 0 else {
            throw WorkerError.invalidPlan("execution user")
        }
        return (uid, gid)
    }
}
