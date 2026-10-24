// L06F1: the host readiness checks, on fixture trees (each check's pass and
// failures, with its exact one-line fix) and on the real host.
import Foundation
import KoalaSystem
import Testing
@testable import KoalaInstall

#if os(Linux)
private struct Tree {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06f1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func write(_ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A host that passes everything.
    func host() throws -> HostReadiness.Host {
        try write("proc/self/cgroup", "0::/user.slice/user-1000.slice/user@1000.service/app.slice/koala.service\n")
        try write("proc/pressure/memory", "some avg10=0.00 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n")
        try write("sys/fs/cgroup/cgroup.controllers", "cpuset cpu io memory hugetlb pids rdma misc\n")
        try write("sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/cgroup.controllers", "cpu memory pids\n")
        try write("run/user/1000/systemd/private", "")
        try write("dev/kvm", "")
        var host = HostReadiness.Host()
        host.proc = root.appendingPathComponent("proc").path
        host.sys = root.appendingPathComponent("sys").path
        host.kvm = root.appendingPathComponent("dev/kvm").path
        host.kernelRelease = "6.14.0-33-generic"
        host.landlockABI = 7
        host.effectiveUser = 1000
        host.runtimeDirectory = root.appendingPathComponent("run/user/1000").path
        host.dataDirectory = root.appendingPathComponent("data/koala").path
        host.secretService = { 0 }
        host.namespaces = { nil }
        return host
    }
}

private func check(_ name: String, _ host: HostReadiness.Host) -> ReadinessCheck {
    HostReadiness.checks(host).first { $0.name == name }!
}

@Test func aReadyHostPassesEveryCheck() throws {
    let tree = try Tree(); defer { tree.remove() }
    let checks = HostReadiness.checks(try tree.host())
    #expect(checks.map(\.name) == ["user", "kernel", "landlock", "kvm", "cgroup", "psi", "session", "storage", "secrets",
                                   "namespaces"])
    #expect(HostReadiness.ready(checks), "\(checks.filter { $0.result == .fail })")
    #expect(checks.filter { $0.result == .info }.map(\.name) == ["storage", "secrets"])
    #expect(checks.allSatisfy { $0.fix == nil })
}

@Test func eachFailureNamesItsFix() throws {
    let tree = try Tree(); defer { tree.remove() }
    var host = try tree.host()
    host.effectiveUser = 0
    #expect(check("user", host) == ReadinessCheck("user", .fail, "running as root", fix: "run koala as your own user, not root"))

    for (release, expected) in [("6.8.0-45-generic", "Linux 6.8 is older than 6.12"), ("5.15.0", "Linux 5.15 is older than 6.12")] {
        host = try tree.host(); host.kernelRelease = release
        #expect(check("kernel", host) == ReadinessCheck("kernel", .fail, expected,
            fix: "install a 6.12+ kernel (Ubuntu 24.04: sudo apt install linux-generic-hwe-24.04), then reboot"))
    }
    host = try tree.host(); host.kernelRelease = "6.12.0"
    #expect(check("kernel", host).result == .pass)

    host = try tree.host(); host.landlockABI = 4
    #expect(check("landlock", host).detail == "Landlock ABI 4 is older than 6")
    host.landlockABI = -1
    #expect(check("landlock", host).detail == "Landlock is off" && check("landlock", host).result == .fail)

    host = try tree.host(); host.kvm = tree.root.appendingPathComponent("dev/missing").path
    #expect(check("kvm", host).fix == "enable virtualization in the firmware, then: sudo modprobe kvm_intel (or kvm_amd)")
    if geteuid() != 0 {
        host = try tree.host()
        #expect(chmod(host.kvm, 0o600) == 0 && chown(host.kvm, geteuid(), getegid()) == 0)
        #expect(chmod(host.kvm, 0) == 0)
        #expect(check("kvm", host).fix == "sudo usermod -aG kvm $USER, then log out and in")
        #expect(chmod(host.kvm, 0o600) == 0)  // the next host() rewrites it
    }

    host = try tree.host(); host.sys = tree.root.appendingPathComponent("v1").path
    #expect(check("cgroup", host).fix == "boot with the unified cgroup hierarchy (systemd.unified_cgroup_hierarchy=1)")
    try tree.write("proc/self/cgroup", "0::/\n")
    host = HostReadiness.Host(); host.proc = tree.root.appendingPathComponent("proc").path
    host.sys = tree.root.appendingPathComponent("sys").path
    #expect(check("cgroup", host).detail == "not inside a systemd user session (/)")
    host = try tree.host()
    try tree.write("sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/cgroup.controllers", "memory pids\n")
    #expect(check("cgroup", host).detail == "cpu not delegated to your session")
    #expect(check("cgroup", host).fix == "delegate them: sudo systemctl edit user@.service, add [Service] Delegate=cpu memory pids")

    host = try tree.host(); host.proc = tree.root.appendingPathComponent("noproc").path
    #expect(check("psi", host) == ReadinessCheck("psi", .fail, "no memory pressure (PSI)", fix: "boot with psi=1"))

    host = try tree.host(); host.runtimeDirectory = nil
    #expect(check("session", host).fix
            == "log in through a systemd session; to keep Koala running when logged out: loginctl enable-linger $USER")
    #expect(!HostReadiness.ready(HostReadiness.checks(host)))
}

@Test func storageAndSecretsAreReportedNotRequired() throws {
    let tree = try Tree(); defer { tree.remove() }
    var host = try tree.host()
    let storage = check("storage", host)
    #expect(storage.result == .info && (storage.detail.hasPrefix("clone:") || storage.detail.hasPrefix("copy:")))
    #expect(try FileManager.default.contentsOfDirectory(atPath: tree.root.path).allSatisfy { !$0.hasPrefix(".koala-clone-check") },
            "no probe file left")
    host.secretService = { 1 }
    #expect(check("secrets", host).detail == "the session's Secret Service (keyring)")
    host.secretService = { -1 }
    #expect(check("secrets", host).detail == "encrypted files (no session bus)")
}

/// The real host (the test container: no user session, maybe no KVM).
/// L09F: namespaces are optional: without them the host is still ready, and
/// the detail says what allows them.
@Test func namespacesAreReportedNotRequired() throws {
    let tree = try Tree(); defer { tree.remove() }
    var host = try tree.host()
    #expect(HostReadiness.namespaces(host) == ReadinessCheck("namespaces", .pass, "each helper gets its own, with a private /proc"))
    host.namespaces = { "uid_map: Operation not permitted" }
    let refused = HostReadiness.namespaces(host)
    #expect(refused == ReadinessCheck("namespaces", .info,
        "unavailable (uid_map: Operation not permitted); the koala package's AppArmor profile allows them"))
    #expect(HostReadiness.ready(HostReadiness.checks(host)))
}

@Test func theRealHostIsChecked() {
    let checks = HostReadiness.checks()
    #expect(checks.count == 10)
    #expect(checks.first { $0.name == "landlock" }?.result == (KoalaSystem.landlockABI() >= 6 ? .pass : .fail))
    #expect(checks.filter { $0.result == .fail }.allSatisfy { $0.fix != nil })
}
#else
@Test func macOSChecksTheInstallersPreflight() {
    let checks = HostReadiness.checks()
    #expect(checks.map(\.name) == ["user", "architecture", "os"])
    #expect(checks.filter { $0.result == .fail }.allSatisfy { $0.fix != nil })
}
#endif
