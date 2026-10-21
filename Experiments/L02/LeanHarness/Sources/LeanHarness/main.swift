// L02B (ADR 0006): Koala's lean guest contract on Cloud Hypervisor, checked the
// way Koala's worker drives containerization on VZ. Prints one PASS/FAIL line
// per check and a RESULT line. Feasibility only; not production code.
//
// Usage: LeanHarness --kernel PATH --initfs PATH --rootfs PATH --ch PATH --virtiofsd PATH --runtime-root DIR
import CloudHypervisor
import Containerization
import ContainerizationExtras
import Crypto
import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: harness plumbing

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok { print("PASS \(name)"); passed += 1 } else { print("FAIL \(name)\(detail().isEmpty ? "" : ": \(detail())")"); failed += 1 }
    fflush(nil)
}
func note(_ text: String) { print("  \(text)"); fflush(nil) }

func argument(_ name: String) -> String {
    let values = CommandLine.arguments
    guard let index = values.firstIndex(of: name), index + 1 < values.count else {
        print("usage: LeanHarness --kernel PATH --initfs PATH --rootfs PATH --ch PATH --virtiofsd PATH --runtime-root DIR")
        exit(2)
    }
    return values[index + 1]
}

/// Collects what a guest process writes to one stream (stdout or stderr).
final class Collector: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var hasher = SHA256()
    private var count = 0
    let keep: Bool
    init(keep: Bool = true) { self.keep = keep }
    func write(_ chunk: Data) throws {
        lock.withLock {
            count += chunk.count
            hasher.update(data: chunk)
            if keep { data.append(chunk) }
        }
    }
    func close() throws {}
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    var byteCount: Int { lock.withLock { count } }
    var digest: String { lock.withLock { hasher.finalize().map { String(format: "%02x", $0) }.joined() } }
}

/// Stdin for a guest process: the given bytes, then end of file.
struct Input: ReaderStream {
    let bytes: Data
    func stream() -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuation.yield(bytes)
            continuation.finish()
        }
    }
}

struct Run { let status: Int32; let stdout: String; let stderr: String; var waitSeconds: Double = 0 }

/// Runs one process in the running container with host-wired stdio.
func run(_ container: LinuxContainer, _ id: String, _ arguments: [String], stdin: Data? = nil,
         stdout: Collector = Collector(), stderr: Collector = Collector(),
         afterStart: ((LinuxProcess) async throws -> Void)? = nil) async throws -> Run {
    let process = try await container.exec(id) { config in
        config.arguments = arguments
        config.workingDirectory = "/"
        config.stdout = stdout
        config.stderr = stderr
        if let stdin { config.stdin = Input(bytes: stdin) }
    }
    try await process.start()
    if let afterStart { try await afterStart(process) }
    let waitStart = Date()
    let status = try await process.wait(timeoutInSeconds: 120)
    let waited = Date().timeIntervalSince(waitStart)
    try? await process.delete()
    return Run(status: status.exitCode, stdout: stdout.text, stderr: stderr.text, waitSeconds: waited)
}

/// PIDs of cloud-hypervisor processes whose command line names `root`.
func hypervisors(under root: String) -> [Int32] {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
    return entries.compactMap { Int32($0) }.filter { pid in
        guard let line = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return false }
        let words = line.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return words.first?.hasSuffix("cloud-hypervisor") == true && words.contains { $0.contains(root) }
    }
}

// MARK: setup

let kernelPath = argument("--kernel"), initfsPath = argument("--initfs"), rootfsPath = argument("--rootfs")
let chPath = argument("--ch"), runtimeRoot = argument("--runtime-root"), virtiofsdPath = argument("--virtiofsd")

// A user-owned runtime root, never /run/containerization (L02A amendment 1).
try FileManager.default.createDirectory(atPath: runtimeRoot, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
var rootStatus = stat()
check("runtime root is user-owned (uid \(getuid()), not root) and 0700",
      getuid() != 0 && stat(runtimeRoot, &rootStatus) == 0 && rootStatus.st_uid == getuid()
        && rootStatus.st_mode & 0o777 == 0o700)

let manager = try CHVirtualMachineManager(
    kernel: Kernel(path: URL(fileURLWithPath: kernelPath), platform: .linuxAmd),
    initialFilesystem: .block(format: "ext4", source: initfsPath, destination: "/", options: ["ro"]),
    chBinary: URL(fileURLWithPath: chPath),
    virtiofsdBinary: URL(fileURLWithPath: virtiofsdPath),
    runtimeRoot: URL(fileURLWithPath: runtimeRoot))

func makeContainer(_ id: String) throws -> LinuxContainer {
    try LinuxContainer(
        id, rootfs: .block(format: "ext4", source: rootfsPath, destination: "/", options: []),
        vmm: manager, vm: VMResources(cpus: 2, memoryInBytes: 1024.mib() + VMResources.guestMemoryOverhead)
    ) { config in
        config.process.arguments = ["/bin/sleep", "3600"]  // the container's main process stays up
        config.process.workingDirectory = "/"
        config.cpus = 2
        config.memoryInBytes = 1024.mib()
    }
}

// MARK: checks in one running VM

let container = try makeContainer("l02b-main")
let booted = Date()
try await container.create()
try await container.start()
note(String(format: "boot to running container: %.2f s", Date().timeIntervalSince(booted)))

// 1. Kernel options, read inside the booted guest (F08's command).
let keys = ["CONFIG_CGROUPS", "CONFIG_CGROUP_BPF", "CONFIG_CGROUP_CPUACCT", "CONFIG_CFS_BANDWIDTH", "CONFIG_MEMCG",
            "CONFIG_CGROUP_PIDS", "CONFIG_NAMESPACES", "CONFIG_UTS_NS", "CONFIG_IPC_NS", "CONFIG_PID_NS",
            "CONFIG_NET_NS", "CONFIG_SECCOMP", "CONFIG_SECCOMP_FILTER", "CONFIG_VETH", "CONFIG_BRIDGE",
            "CONFIG_BRIDGE_NETFILTER", "CONFIG_NETFILTER", "CONFIG_NF_CONNTRACK", "CONFIG_NF_NAT",
            "CONFIG_NF_TABLES", "CONFIG_NFT_NAT", "CONFIG_NFT_MASQ", "CONFIG_IP_NF_IPTABLES",
            "CONFIG_OVERLAY_FS", "CONFIG_EXT4_FS", "CONFIG_VIRTIO_BLK", "CONFIG_VIRTIO_NET", "CONFIG_VSOCKETS",
            "CONFIG_VIRTIO_VSOCKETS", "CONFIG_VIRTIO_BALLOON"]
let options = try await run(container, "options", ["/bin/sh", "-c",
    "set -e; test -r /proc/config.gz; for k in \(keys.joined(separator: " ")); do v=$(zcat /proc/config.gz | grep -m1 \"^$k=\" || true); test -n \"$v\" || { echo \"$k=missing\"; continue; }; echo \"$v\"; done"])
let missing = options.stdout.split(separator: "\n").filter { !($0.hasSuffix("=y") || $0.hasSuffix("=m")) }
check("all \(keys.count) F08 kernel options present in the booted guest (/proc/config.gz)",
      options.status == 0 && missing.isEmpty && options.stdout.split(separator: "\n").count == keys.count,
      "status \(options.status), missing \(missing), stderr \(options.stderr)")
let release = try await run(container, "release", ["/bin/uname", "-r"])
note("guest kernel \(release.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")

// 2. Stdio wired by the host: separate stdout and stderr, stdin reaches the process.
let streams = try await run(container, "streams", ["/bin/sh", "-c", "echo out; echo err >&2"])
check("stdout and stderr come back separately, without a terminal",
      streams.status == 0 && streams.stdout == "out\n" && streams.stderr == "err\n",
      "stdout '\(streams.stdout)' stderr '\(streams.stderr)'")
let piped = try await run(container, "stdin", ["/usr/bin/tr", "a-z", "A-Z"], stdin: Data("koala stdin\n".utf8))
check("host stdin reaches the guest process", piped.status == 0 && piped.stdout == "KOALA STDIN\n", "'\(piped.stdout)'")

// 3. Exit status and a signal.
let seven = try await run(container, "exit7", ["/bin/sh", "-c", "exit 7"])
check("exit status 7 is reported exactly", seven.status == 7, "got \(seven.status)")
let signalled = try await run(container, "signal", ["/bin/sleep", "60"]) { process in
    try await Task.sleep(for: .milliseconds(300))
    try await process.kill(Signal(rawValue: SIGTERM))
}
note("SIGTERM'd process exit code \(signalled.status)")
check("a SIGTERM sent to a guest process ends it, reported as 128+15", signalled.status == 143, "got \(signalled.status)")

// 4. Several execs at once in the same VM, each with its own output.
let concurrent = try await withThrowingTaskGroup(of: (Int, Run).self) { group in
    for index in 0..<3 {
        group.addTask { (index, try await run(container, "concurrent-\(index)",
                                               ["/bin/sh", "-c", "sleep 0.5; echo process-\(index)"])) }
    }
    var results: [Int: Run] = [:]
    for try await (index, result) in group { results[index] = result }
    return results
}
check("three concurrent execs each get exactly their own output",
      (0..<3).allSatisfy { concurrent[$0]?.status == 0 && concurrent[$0]?.stdout == "process-\($0)\n" })

// 5. 64 MiB of output arrives intact.
let large = Collector(keep: false)
let produced = try await run(container, "large", ["/bin/sh", "-c",
    "head -c 67108864 /dev/zero | tr '\\\\000' 'k' | tee /tmp/large | sha256sum | cut -d' ' -f1 >&2; cat /tmp/large"],
    stdout: large)
let guestDigest = produced.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
check("64 MiB of guest output arrives intact (SHA-256 matches the guest's)",
      produced.status == 0 && large.byteCount == 67_108_864 && large.digest == guestDigest,
      "bytes \(large.byteCount), host \(large.digest), guest \(guestDigest)")

// 5b. Is any loss an exit race? Repeat, immediate exit vs. a pause before exit.
let drainRounds = Int(ProcessInfo.processInfo.environment["L02B_DRAIN_ROUNDS"] ?? "5") ?? 5
var drainLosses = 0
for pause in ["", "sleep 1; "] {
    var results: [String] = []
    for attempt in 0..<drainRounds {
        let sink = Collector(keep: false)
        let run = try await run(container, "drain-\(pause.isEmpty ? "now" : "pause")-\(attempt)", ["/bin/sh", "-c",
            "head -c 67108864 /dev/urandom > /tmp/blob; sha256sum /tmp/blob | cut -d' ' -f1 >&2; cat /tmp/blob; \(pause)exit 0"],
            stdout: sink)
        let intact = sink.byteCount == 67_108_864 && sink.digest == run.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !intact { drainLosses += 1 }
        results.append((intact ? "ok" : "SHORT \(67_108_864 - sink.byteCount)") + String(format: " (wait %.1fs)", run.waitSeconds))
    }
    note("64 MiB x\(drainRounds), \(pause.isEmpty ? "immediate exit" : "1 s pause before exit"): \(results.joined(separator: ", "))")
}
check("repeated 64 MiB transfers all arrive intact (\(2 * drainRounds) runs)", drainLosses == 0, "\(drainLosses) lost data")

// 6. Resources as configured.
let cpuView = try await run(container, "cpu-view", ["/bin/sh", "-c",
    "echo online=$(cat /sys/devices/system/cpu/online) cpuinfo=$(grep -c ^processor /proc/cpuinfo) nproc=$(nproc) allowed=$(grep Cpus_allowed_list /proc/self/status | cut -f2) quota=$(cat /sys/fs/cgroup/cpu.max 2>/dev/null)"])
note("guest CPU view: \(cpuView.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
let cpuLog = try await run(container, "cpu-log", ["/bin/sh", "-c", "dmesg | grep -iE 'smp|cpu|apic|acpi: (madt|lapic)' | head -25"])
for line in cpuLog.stdout.split(separator: "\n") { note("dmesg: \(line)") }
let resources = try await run(container, "resources", ["/bin/sh", "-c", "nproc; awk '/MemTotal/ {print $2}' /proc/meminfo"])
let lines = resources.stdout.split(separator: "\n").map(String.init)
let memoryKiB = Int(lines.last ?? "") ?? 0
note("guest nproc \(lines.first ?? "?"), MemTotal \(memoryKiB) KiB")
check("guest sees 2 CPUs and about 1 GiB of memory",
      lines.first == "2" && memoryKiB > 900_000 && memoryKiB < 1_300_000, resources.stdout)

// 7. Graceful stop: the VM and its hypervisor end, and the runtime root is clean.
let pidsBefore = hypervisors(under: runtimeRoot)
note("cloud-hypervisor processes while running: \(pidsBefore)")
try await container.stop()
try await Task.sleep(for: .milliseconds(500))
let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot)) ?? []
check("graceful stop ends the hypervisor process and leaves the runtime root empty",
      pidsBefore.count == 1 && hypervisors(under: runtimeRoot).isEmpty && leftovers.isEmpty,
      "before \(pidsBefore), after \(hypervisors(under: runtimeRoot)), leftovers \(leftovers)")

// MARK: forced stop, then a fresh VM

let second = try makeContainer("l02b-forced")
try await second.create()
try await second.start()
let victims = hypervisors(under: runtimeRoot)
victims.forEach { _ = kill($0, SIGKILL) }
try await Task.sleep(for: .seconds(1))
var afterKill = "no error"
do { _ = try await run(second, "after-kill", ["/bin/true"]) } catch { afterKill = "\(error)" }
note("exec after the hypervisor was killed: \(afterKill)")
try? await second.stop()
let third = try makeContainer("l02b-after-forced")
try await third.create()
try await third.start()
let alive = try await run(third, "alive", ["/bin/echo", "alive"])
try await third.stop()
check("after the hypervisor is killed, the VM is unusable and a new VM boots",
      victims.count == 1 && afterKill != "no error" && alive.stdout == "alive\n",
      "victims \(victims), after kill '\(afterKill)', new VM '\(alive.stdout)'")

// MARK: balloon

// LinuxContainer passes no VM extensions, so this manager wraps the Cloud
// Hypervisor one: it adds a balloon to the VmConfig (CHInstanceExtension) and
// keeps the instance, whose setBalloonSize/memoryActualSize the fork adds (F2).
// Cloud Hypervisor's balloon size is the memory taken from the guest; VZ's
// target is the memory the guest keeps.
struct Balloon: CHInstanceExtension {
    func configureCH(_ config: inout CloudHypervisor.VmConfig) throws {
        config.balloon = CloudHypervisor.BalloonConfig(size: 0, deflateOnOom: false)
    }
}
final class BalloonManager: VirtualMachineManager, @unchecked Sendable {
    let inner: CHVirtualMachineManager
    private(set) var instance: CHVirtualMachineInstance?
    init(_ inner: CHVirtualMachineManager) { self.inner = inner }
    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(Balloon())
        let created = try await inner.create(config: StandardVMConfig(configuration: configuration))
        instance = created as? CHVirtualMachineInstance
        return created
    }
}

let balloonManager = BalloonManager(manager)
let ballooned = try LinuxContainer(
    "l02b-balloon", rootfs: .block(format: "ext4", source: rootfsPath, destination: "/", options: []),
    vmm: balloonManager, vm: VMResources(cpus: 2, memoryInBytes: 1024.mib() + VMResources.guestMemoryOverhead)
) { config in
    config.process.arguments = ["/bin/sleep", "3600"]
    config.process.workingDirectory = "/"
    config.cpus = 2
    config.memoryInBytes = 1024.mib()
}
try await ballooned.create()
try await ballooned.start()
func guestMemTotalKiB() async throws -> Int {
    Int(try await run(ballooned, "memtotal-\(UUID().uuidString.prefix(8))", ["/bin/sh", "-c", "awk '/MemTotal/ {print $2}' /proc/meminfo"])
        .stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}
// The guest driver moves pages at its own pace; poll until the host's figure settles.
func settle(_ vm: CHVirtualMachineInstance, to expected: UInt64) async throws -> (UInt64, Double) {
    let started = Date()
    var actual = try await vm.memoryActualSize() ?? 0
    while Date().timeIntervalSince(started) < 30 {
        actual = try await vm.memoryActualSize() ?? 0
        if actual <= expected + 16.mib() && actual + 16.mib() >= expected { break }
        try await Task.sleep(for: .milliseconds(200))
    }
    return (actual, Date().timeIntervalSince(started))
}
if let vm = balloonManager.instance {
    let full = try await vm.memoryActualSize() ?? 0
    let fullKiB = try await guestMemTotalKiB()
    try await vm.setBalloonSize(512.mib())
    let (inflated, inflateSeconds) = try await settle(vm, to: full > 512.mib() ? full - 512.mib() : 0)
    let inflatedKiB = try await guestMemTotalKiB()
    try await vm.setBalloonSize(0)
    let (deflated, deflateSeconds) = try await settle(vm, to: full)
    let deflatedKiB = try await guestMemTotalKiB()
    let mib = { (bytes: UInt64) in bytes / 1_048_576 }
    note("host memory_actual_size: \(mib(full)) MiB, balloon 512 MiB: \(mib(inflated)) MiB "
         + String(format: "(%.1f s)", inflateSeconds) + ", balloon 0: \(mib(deflated)) MiB " + String(format: "(%.1f s)", deflateSeconds))
    note("guest MemTotal: \(fullKiB) KiB, \(inflatedKiB) KiB, \(deflatedKiB) KiB")
    let tolerance: UInt64 = 16.mib()
    check("the balloon inflates by 512 MiB and deflates again (host and guest agree)",
          full > 0 && inflated + 512.mib() <= full + tolerance && inflated + 512.mib() + tolerance >= full
            && deflated + tolerance >= full
            && fullKiB - inflatedKiB > 500 * 1024 && fullKiB - inflatedKiB < 540 * 1024 && deflatedKiB + 16 * 1024 >= fullKiB,
          "host \(full) -> \(inflated) -> \(deflated) bytes, guest \(fullKiB) -> \(inflatedKiB) -> \(deflatedKiB) KiB")
} else {
    check("the balloon inflates by 512 MiB and deflates again (host and guest agree)", false, "no Cloud Hypervisor instance")
}
try await ballooned.stop()

// MARK: shares (L02C1)

// Two host directories shared into one VM through containerization's
// Mount.share: one read-only, one read-write. virtiofsd runs as this user.
func lstatOf(_ path: String) -> stat? { var st = stat(); return lstat(path, &st) == 0 ? st : nil }
func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func virtiofsds(under root: String) -> [(pid: Int32, uid: String)] {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
    return entries.compactMap { Int32($0) }.compactMap { pid in
        guard let line = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return nil }
        let words = line.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        guard words.first?.hasSuffix("virtiofsd") == true, words.contains(where: { $0.contains(root) }) else { return nil }
        let status = (try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)) ?? ""
        let uid = status.split(separator: "\n").first { $0.hasPrefix("Uid:") }?.split(separator: "\t").dropFirst().first ?? "?"
        return (pid, String(uid))
    }
}

let sharesRoot = (runtimeRoot as NSString).deletingLastPathComponent + "/shares"
try? FileManager.default.removeItem(atPath: sharesRoot)
for dir in ["ro", "rw", "outside"] {
    try FileManager.default.createDirectory(atPath: "\(sharesRoot)/\(dir)", withIntermediateDirectories: true)
}
let roBytes = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
try roBytes.write(to: URL(fileURLWithPath: "\(sharesRoot)/ro/data"))
try Data("delete me\n".utf8).write(to: URL(fileURLWithPath: "\(sharesRoot)/rw/doomed"))
try Data("not shared\n".utf8).write(to: URL(fileURLWithPath: "\(sharesRoot)/outside/secret-l02c1"))

let shared = try LinuxContainer(
    "l02c1-shares", rootfs: .block(format: "ext4", source: rootfsPath, destination: "/", options: []),
    vmm: manager, vm: VMResources(cpus: 2, memoryInBytes: 1024.mib() + VMResources.guestMemoryOverhead)
) { config in
    config.process.arguments = ["/bin/sleep", "3600"]
    config.process.workingDirectory = "/"
    config.cpus = 2
    config.memoryInBytes = 1024.mib()
    config.mounts.append(.share(source: "\(sharesRoot)/ro", destination: "/mnt/ro", options: ["ro"]))
    config.mounts.append(.share(source: "\(sharesRoot)/rw", destination: "/mnt/rw"))
}
try await shared.create()
try await shared.start()
let daemons = virtiofsds(under: runtimeRoot)
note("virtiofsd while running: \(daemons.map { "pid \($0.pid) uid \($0.uid)" })")

// 1. Read-only.
let ro = try await run(shared, "ro", ["/bin/sh", "-c", """
    echo sha=$(sha256sum /mnt/ro/data | cut -d' ' -f1)
    echo create=$(sh -c 'echo x > /mnt/ro/new' 2>&1 | sed 's/.*: //')
    echo append=$(sh -c 'echo x >> /mnt/ro/data' 2>&1 | sed 's/.*: //')
    echo delete=$(rm /mnt/ro/data 2>&1 | sed 's/.*: //')
    """])
note("read-only share: \(ro.stdout.split(separator: "\n").joined(separator: ", "))")
let roUnchanged = (try? Data(contentsOf: URL(fileURLWithPath: "\(sharesRoot)/ro/data"))) == roBytes
    && !FileManager.default.fileExists(atPath: "\(sharesRoot)/ro/new")
check("read-only share: the guest reads exact bytes and every write fails with EROFS; the host is unchanged",
      ro.stdout.contains("sha=\(sha(roBytes))") && ro.stdout.components(separatedBy: "Read-only file system").count == 4 && roUnchanged,
      ro.stdout + ro.stderr)

// 2. Read-write.
let rw = try await run(shared, "rw", ["/bin/sh", "-c",
    "head -c 2097152 /dev/urandom > /mnt/rw/fromguest && sync && echo sha=$(sha256sum /mnt/rw/fromguest | cut -d' ' -f1); rm /mnt/rw/doomed && echo deleted"])
let fromGuest = (try? Data(contentsOf: URL(fileURLWithPath: "\(sharesRoot)/rw/fromguest"))) ?? Data()
let fromGuestOwner = lstatOf("\(sharesRoot)/rw/fromguest")?.st_uid
note("read-write share: guest \(rw.stdout.split(separator: "\n").joined(separator: ", ")); host \(fromGuest.count) bytes, owner uid \(fromGuestOwner.map(String.init) ?? "none")")
check("read-write share: guest writes reach the host intact, a guest delete removes the host file, files are owned by uid \(getuid())",
      fromGuest.count == 2_097_152 && rw.stdout.contains("sha=\(sha(fromGuest))") && rw.stdout.contains("deleted")
        && !FileManager.default.fileExists(atPath: "\(sharesRoot)/rw/doomed") && fromGuestOwner == getuid(),
      rw.stdout + rw.stderr)

// 3. Host changes after start are visible in the guest.
let late = Data("written by the host after the VM started \(UUID())\n".utf8)
try late.write(to: URL(fileURLWithPath: "\(sharesRoot)/rw/fromhost"))
let seen = try await run(shared, "late", ["/bin/cat", "/mnt/rw/fromhost"])
check("a file the host writes after start is readable in the guest", seen.stdout == String(decoding: late, as: UTF8.self), seen.stdout + seen.stderr)

// 4. Adversarial: the guest's root gains no host privilege through the share.
let attack = try await run(shared, "attack", ["/bin/sh", "-c", """
    echo guest_uid=$(id -u)
    touch /mnt/rw/own; chown 0:0 /mnt/rw/own 2>&1 | sed 's/.*: /chown_error=/'
    echo own_owner_in_guest=$(stat -c %u /mnt/rw/own)
    mknod /mnt/rw/mem c 1 1 2>&1 | sed 's/.*: /mknod_error=/'
    touch /mnt/rw/suid; chmod 4755 /mnt/rw/suid 2>&1 | sed 's/.*: /chmod_error=/'
    ln -s /etc/shadow /mnt/rw/link
    echo link_reads_guest_file=$( [ "$(sha256sum < /mnt/rw/link)" = "$(sha256sum < /etc/shadow)" ] && echo yes || echo no)
    echo outside_visible=$(find / -xdev -name secret-l02c1 2>/dev/null | wc -l)$(find /mnt -name secret-l02c1 2>/dev/null | wc -l)
    """])
note("guest attempts: \(attack.stdout.split(separator: "\n").joined(separator: ", "))")
let own = lstatOf("\(sharesRoot)/rw/own"), mem = lstatOf("\(sharesRoot)/rw/mem")
let suid = lstatOf("\(sharesRoot)/rw/suid"), link = lstatOf("\(sharesRoot)/rw/link")
let linkTarget = (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(sharesRoot)/rw/link")) ?? "none"
let memType = mem.map { $0.st_mode & S_IFMT == S_IFCHR ? "char device" : String(format: "mode %o", $0.st_mode) } ?? "absent"
note("host view: own uid \(own.map { String($0.st_uid) } ?? "absent"); mem \(memType); suid uid \(suid.map { String($0.st_uid) } ?? "absent") mode \(suid.map { String(format: "%o", $0.st_mode & 0o7777) } ?? "-"); link -> \(linkTarget)")
check("the guest's root cannot make a root-owned file, a device node, a root setuid file or a host path through the share",
      own != nil && own!.st_uid == getuid() && (mem == nil || mem!.st_mode & S_IFMT != S_IFCHR)
        && suid != nil && suid!.st_uid == getuid() && link.map { $0.st_mode & S_IFMT == S_IFLNK } == true
        && attack.stdout.contains("link_reads_guest_file=yes") && attack.stdout.contains("outside_visible=00"),
      attack.stdout + attack.stderr)

// 5. Lifecycle.
try await shared.stop()
try await Task.sleep(for: .milliseconds(500))
let afterStop = virtiofsds(under: runtimeRoot)
let leftoverShares = (try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot)) ?? []
check("one virtiofsd per share runs as uid \(getuid()); none is left after stop and the runtime root is empty",
      daemons.count == 2 && daemons.allSatisfy { $0.uid == String(getuid()) } && afterStop.isEmpty && leftoverShares.isEmpty,
      "running \(daemons), after \(afterStop), leftovers \(leftoverShares)")

print("RESULT \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
