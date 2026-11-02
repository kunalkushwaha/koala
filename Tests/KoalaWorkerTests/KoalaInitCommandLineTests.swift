import Testing
@testable import KoalaWorker

// R05B2: with a runtime that has koala-init (guest protocol 1.1), the guest
// boots it first, and it runs the real init named after `--`.

private let lean = "console=hvc0 tsc=reliable panic=0 init=/sbin/vminitd ro rootfstype=ext4 root=/dev/vda"
private let fullArguments = "rw init=/sbin/init systemd.unified_cgroup_hierarchy=1 "
    + "systemd.legacy_systemd_cgroup_controller=0 systemd.getty_auto=0"

@Test func aLeanLineIsUnchangedWithoutKoalaInit() {
    #expect(WorkerBackendChecks.kernelCommandLine(lean, full: false, koalaInit: false) == lean)
    #expect(WorkerBackendChecks.kernelCommandLine(nil, full: false, koalaInit: false) == nil)
}

@Test func theFullLineIsTodaysWithoutKoalaInit() {
    #expect(WorkerBackendChecks.kernelCommandLine(lean, full: true, koalaInit: false)
        == "console=hvc0 tsc=reliable panic=0 rootfstype=ext4 root=/dev/vda " + fullArguments)
}

@Test func withKoalaInitTheLeanGuestBootsItAndThenVminitd() {
    #expect(WorkerBackendChecks.kernelCommandLine(lean, full: false, koalaInit: true)
        == "console=hvc0 tsc=reliable panic=0 init=/sbin/koala-init ro rootfstype=ext4 root=/dev/vda -- /sbin/vminitd")
}

@Test func withKoalaInitTheFullGuestBootsItAndThenSystemd() {
    let line = WorkerBackendChecks.kernelCommandLine(lean, full: true, koalaInit: true)
    #expect(line == "console=hvc0 tsc=reliable panic=0 rootfstype=ext4 root=/dev/vda "
        + fullArguments.replacingOccurrences(of: "init=/sbin/init", with: "init=/sbin/koala-init")
        + " -- /sbin/init")
    // Exactly one init=, and the real init is the last argument, after `--`.
    let tokens = line!.split(separator: " ")
    #expect(tokens.filter { $0.hasPrefix("init=") } == ["init=/sbin/koala-init"])
    #expect(tokens.suffix(2) == ["--", "/sbin/init"])
}

@Test func aLineThatCantTakeKoalaInitKeepsItsInit() {
    // Already holding `--`: what follows is init's, so it isn't moved.
    let dashed = lean + " -- extra"
    #expect(WorkerBackendChecks.kernelCommandLine(dashed, full: false, koalaInit: true) == dashed)
    // No init= at all: nothing to wrap.
    let bare = "console=hvc0 root=/dev/vda"
    #expect(WorkerBackendChecks.kernelCommandLine(bare, full: false, koalaInit: true) == bare)
    // Already koala-init: not wrapped twice.
    let wrapped = "console=hvc0 init=/sbin/koala-init"
    #expect(WorkerBackendChecks.kernelCommandLine(wrapped, full: false, koalaInit: true) == wrapped)
}

@Test func koalaInitStartsAtProtocolOnePointOne() {
    #expect(WorkerBackendChecks.koalaInitProtocolMinor == 1)
}
