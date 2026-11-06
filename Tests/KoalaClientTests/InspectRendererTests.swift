import Foundation
import KoalaSystem
import Testing
@testable import KoalaClient

// W12: the human views. Inputs are the API's shapes, taken from real
// evidence (B01A3's `inspect --json` of the Hermes VM, W09A2A's stats).

private let utc = TimeZone(identifier: "UTC")!

private func failedHermes() -> [String: Any] { [
    "id": "8f6d5663-ce25-473e-be8f-3f568c385aa2", "name": "hermes", "mode": "service", "observedState": "Failed",
    "specGeneration": 3, "cleanupPolicy": "retain", "currentRunId": NSNull(), "primaryExecutionId": NSNull(),
    "lastFailure": ["at": "2026-10-13T08:26:15.986Z", "code": "GRANT_REQUIRED",
                    "operationId": "5c502276-7670-443d-81cd-6a69b2972e87"],
    "network": ["aliases": [], "attached": false, "published": [],
                "brokers": [["grant": "openai", "guestAddress": "198.19.0.1", "name": "openai.broker.koala.internal",
                             "policy": "hermes-openai", "port": 80, "limits": [:]]]] as [String: Any],
    "spec": [
        "name": "hermes", "mode": "service", "profile": "lean", "labels": [:],
        "image": ["kind": "oci", "platform": "\(HostPlatform.guest)", "reference": "docker.io/nousresearch/hermes-agent:latest",
                  "digest": "sha256:1697e5df232a46c52650a612e9637bb3b0fffc70650af9c33eb593c45f70688f"],
        "network": ["internet": false, "allow": [["kind": "broker", "name": "openai", "policy": "hermes-openai"]],
                    "publish": [["guestPort": 8642, "hostAddress": "127.0.0.1", "hostPort": 8642, "protocol": "tcp",
                                 "scope": "loopback"]]],
        "process": ["arguments": ["gateway", "run"],
                    "environment": ["API_SERVER_ENABLED": "true", "API_SERVER_HOST": "0.0.0.0"]],
        "resources": ["diskMiB": 6144, "memoryMiB": 2048, "vcpus": 2],
        "runtime": ["bundleDigest": "sha256:8888888888888888888888888888888888888888888888888888888888888888"],
        "secrets": [], "shares": [],
        "volumes": [["destination": "/opt/data", "name": "hermes-data", "readOnly": false]],
    ] as [String: Any],
] }

@Test func inspectDescribesAFailedVMCompletely() {
    let lines = InspectRenderer.vm(failedHermes(), zone: utc)
    print(lines.joined(separator: "\n"))
    #expect(lines == [
        "hermes (8f6d5663-ce25-473e-be8f-3f568c385aa2)",
        "  state      Failed: GRANT_REQUIRED at 2026-10-13 08:26:15 GMT",
        "  mode       service, lean profile",
        "  image      docker.io/nousresearch/hermes-agent:latest",
        "             \(HostPlatform.guestArchitecture) digest sha256:1697e5df232a…",
        "  resources  2 vCPUs, 2 GiB memory, 6 GiB disk",
        "  command    the image's entrypoint, with: gateway run",
        "  user       the image's",
        "  env        API_SERVER_ENABLED=true",
        "             API_SERVER_HOST=0.0.0.0",
        "  internet   off",
        "  grants     broker openai -> policy hermes-openai (openai.broker.koala.internal)",
        "  published  127.0.0.1:8642 -> 8642/tcp (loopback), not listening",
        "  volumes    hermes-data at /opt/data, read-write",
        "  shares     none",
        "  secrets    none",
        "  run        none",
        "  spec       generation 3; cleanup: retain",
    ])
}

@Test func inspectShowsALiveRunWithItsListenersGrantsSharesAndSecrets() {
    var vm = failedHermes()
    vm["observedState"] = "Running"; vm["currentRunId"] = "run-1"; vm["primaryExecutionId"] = "exec-1"
    vm["lastFailure"] = ["code": "OLD", "operationId": "o"]  // shown only while Failed
    vm["network"] = ["attached": true,
                     "aliases": [["name": "host-1.koala.internal", "guestAddress": "198.18.0.1", "finalAddress": "127.0.0.1"]],
                     "published": [["protocol": "tcp", "scope": "loopback", "hostAddress": "127.0.0.1", "hostPort": 54321, "guestPort": 8080],
                                   ["protocol": "udp", "scope": "loopback", "hostAddress": "::1", "hostPort": 5353, "guestPort": 53],
                                   ["protocol": "tcp", "scope": "lan", "hostAddress": "0.0.0.0", "hostPort": 80, "guestPort": 80]]] as [String: Any]
    var spec = vm["spec"] as! [String: Any]
    spec["process"] = ["entrypoint": ["/bin/sh", "-c"], "arguments": ["echo 'hi there'"], "user": "app:app",
                       "workingDirectory": "/work", "timeoutSeconds": 30]
    spec["network"] = ["internet": true, "publish": [],
                       "allow": [["kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [5432, 6379]],
                                 ["kind": "lan", "cidr": "192.168.1.20/32", "protocol": "udp", "ports": [53]],
                                 ["kind": "broker", "name": "claude", "policy": "anthropic-main", "limits": ["requestsPerMinute": 30]]]]
    spec["shares"] = [["source": "/Users/me/project", "destination": "/workspace", "readOnly": true]]
    spec["secrets"] = [["name": "gh-token", "mode": "environment", "variable": "GH_TOKEN"], ["name": "tls", "mode": "file", "destination": "/etc/tls.pem"]]
    spec["resources"] = ["vcpus": 1, "memoryMiB": 1536, "diskMiB": 1024]
    vm["spec"] = spec
    let lines = InspectRenderer.vm(vm, zone: utc)
    #expect(lines[1] == "  state      Running")
    #expect(lines.contains("  run        run-1"))
    #expect(lines.contains("  resources  1 vCPU, 1536 MiB memory, 1 GiB disk"))
    #expect(lines.contains("  command    /bin/sh -c 'echo '\\''hi there'\\'''"))
    #expect(lines.contains("  user       app:app") && lines.contains("  workdir    /work") && lines.contains("  timeout    30 s"))
    #expect(lines.contains("  internet   on"))
    #expect(lines.contains("  grants     host-service 127.0.0.1:5432,6379/tcp"))
    #expect(lines.contains("             lan 192.168.1.20/32:53/udp"))
    #expect(lines.contains("             broker claude -> policy anthropic-main (claude.broker.koala.internal), limits: requestsPerMinute 30"))
    #expect(lines.contains("  names      host-1.koala.internal -> 127.0.0.1"))
    // The live listeners, as S01B2B's validator expects them.
    #expect(lines.contains("  published  127.0.0.1:54321 -> 8080/tcp (loopback)"))
    #expect(lines.contains("             [::1]:5353 -> 53/udp (loopback)"))
    #expect(lines.contains("             0.0.0.0:80 -> 80/tcp (lan)"))
    #expect(lines.contains("  shares     /Users/me/project at /workspace, read-only"))
    #expect(lines.contains("  secrets    gh-token as $GH_TOKEN"))
    #expect(lines.contains("             tls as the file /etc/tls.pem"))
    #expect(lines.contains("  run        run-1") && lines.contains("             primary execution exec-1"))
    #expect(!lines.contains { $0.contains("OLD") })
    // Attached with nothing published: an empty list, not the spec's entries.
    vm["network"] = ["attached": true, "published": []] as [String: Any]
    #expect(InspectRenderer.vm(vm, zone: utc).contains("  published  none"))
}

@Test func untrustedValuesCannotDriveTheTerminal() {
    var vm = failedHermes()
    vm["name"] = "evil\u{1b}[2J"
    var spec = vm["spec"] as! [String: Any]
    spec["process"] = ["environment": ["X": "\u{1b}]0;title\u{07}"], "arguments": ["\u{1b}[31mred"]]
    spec["volumes"] = [["name": "v\u{9b}2J", "destination": "/d", "readOnly": true]]
    vm["spec"] = spec
    let text = InspectRenderer.vm(vm, zone: utc).joined(separator: "\n")
        + InspectRenderer.secret(["name": "s\u{1b}[H", "version": 1, "byteCount": 2], zone: utc).joined()
        + InspectRenderer.labeled(title: "t", [("l", ["\u{1b}c"])]).joined()
    #expect(!text.unicodeScalars.contains { $0 == "\u{1b}" || $0 == "\u{9b}" || $0 == "\u{07}" })
}

@Test func statsReadsAsReservationsWithUnits() {
    let running: [String: Any] = [
        "vmId": "0907eb99-5fe4-433d-a6f9-807ac00ab4f3", "name": "web", "observedState": "Running",
        "currentRunId": "aadb31a0-b612-4b14-bc63-77feac4ef62d", "provenance": "manager-reservations",
        "sampledAt": "2026-10-07T06:44:11.302Z",
        "host": ["mode": "environment", "startedAt": "2026-10-07T06:44:09.405Z", "guestMemoryBytes": 536870912,
                 "hostOverheadBytes": 201326592, "diskGrowthBytes": 1073741824],
        "guest": ["available": false, "reason": "no guest metrics channel in v0.1"],
    ]
    let lines = InspectRenderer.stats(running, zone: utc)
    #expect(lines == [
        "web (0907eb99-5fe4-433d-a6f9-807ac00ab4f3)",
        "  state      Running, run aadb31a0-b612-4b14-bc63-77feac4ef62d",
        "  started    2026-10-07 06:44:09 GMT",
        "  memory     512 MiB for the guest, plus 192 MiB host overhead, reserved by the manager",
        "  disk       1 GiB for growth, reserved by the manager",
        "  guest      no figures from inside the guest (no guest metrics channel in v0.1)",
        "  sampled    2026-10-07 06:44:11 GMT",
    ])
    var stopped = running; stopped["host"] = NSNull(); stopped["currentRunId"] = NSNull(); stopped["observedState"] = "Stopped"
    #expect(InspectRenderer.stats(stopped, zone: utc).contains("  memory     none (no live run)"))
}

@Test func executionStatesReadAsSentences() {
    let base: [String: Any] = ["executionId": "e1", "vmId": "vm", "runId": "r", "kind": "exec", "state": "Exited",
                               "startedAt": "2026-10-13T08:00:00Z", "finishedAt": "2026-10-13T08:00:01.500Z",
                               "logsTruncated": false]
    var exited = base; exited["exitCode"] = 0
    #expect(InspectRenderer.execution(exited, zone: utc) == [
        "execution e1", "  state      exited with code 0", "  vm         vm, run r", "  kind       exec",
        "  started    2026-10-13 08:00:00 GMT", "  finished   2026-10-13 08:00:01 GMT (after 1.5 s)", "  logs       complete",
    ])
    var killed = base; killed["signal"] = 9; killed["logsTruncated"] = true
    #expect(InspectRenderer.execution(killed, zone: utc).contains("  state      killed by signal 9"))
    #expect(InspectRenderer.execution(killed, zone: utc).contains("  logs       truncated"))
    var failed = base; failed["state"] = "Failed"; failed["reason"] = "EXEC_START_FAILED"
    #expect(InspectRenderer.execution(failed, zone: utc).contains("  state      failed: EXEC_START_FAILED"))
    var running = base; running["state"] = "Running"; running["finishedAt"] = NSNull(); running["deadlineAt"] = "2026-10-13T09:00:00Z"
    let lines = InspectRenderer.execution(running, zone: utc)
    #expect(lines.contains("  state      running") && lines.contains("  deadline   2026-10-13 09:00:00 GMT"))
    #expect(!lines.contains { $0.contains("finished") })
}

@Test func secretsCredentialsAndSystemInfoRead() {
    // As W09A3's validator expects the secret view.
    #expect(InspectRenderer.secret(["name": "build-token", "version": 2, "byteCount": 51, "updatedAt": "2026-10-06T01:02:03Z"], zone: utc) == [
        "build-token", "  value      51 bytes, never shown", "  version    2", "  updated    2026-10-06 01:02:03 GMT",
    ])
    // L06D3a: where the broker keeps credentials, per host.
    #if canImport(Darwin)
    #expect(InspectRenderer.credential(["name": "openai-main", "exists": true]) == [
        "openai-main", "  stored     yes, in your login keychain for the broker; never shown",
    ])
    #else
    #expect(InspectRenderer.credential(["name": "openai-main", "exists": true]) == [
        "openai-main", "  stored     yes, in the broker's encrypted credential files; never shown",
    ])
    #endif
    #expect(InspectRenderer.systemInfo(["installation": ["verified": true, "executable": "/x/koala-manager"],
                                        "manager": ["serverBuild": "0.1.0"]]) == [
        "koala", "  install    verified, /x/koala-manager", "  manager    running, build 0.1.0",
    ])
    #expect(InspectRenderer.systemInfo(["installation": ["verified": false, "reason": "no plist"], "manager": NSNull()]) == [
        "koala", "  install    unverified (no plist)", "  manager    not reachable",
    ])
    // W08D1: how long events are kept, in days when whole, else hours.
    func withRetention(_ hours: Int) -> [String] {
        InspectRenderer.systemInfo(["installation": ["verified": true, "executable": "/x/koala-manager"],
                                    "manager": ["serverBuild": "0.1.0",
                                                "retention": ["auditHours": hours, "completedLogHours": 24]]])
    }
    #expect(withRetention(720) == [
        "koala", "  install    verified, /x/koala-manager", "  manager    running, build 0.1.0",
        "  events     kept 30 days",
    ])
    #expect(withRetention(24).last == "  events     kept 1 day")
    #expect(withRetention(721).last == "  events     kept 721 hours")
    #expect(withRetention(1).last == "  events     kept 1 hour")
}

@Test func unitsAndTimesAreReadable() {
    #expect(InspectRenderer.bytes(1) == "1 byte" && InspectRenderer.bytes(51) == "51 bytes")
    #expect(InspectRenderer.bytes(1536) == "1.5 KiB" && InspectRenderer.bytes(201326592) == "192 MiB")
    #expect(InspectRenderer.bytes(3 << 29) == "1.5 GiB" && InspectRenderer.bytes(1 << 30) == "1 GiB")
    #expect(InspectRenderer.size(miB: 512) == "512 MiB" && InspectRenderer.size(miB: 6144) == "6 GiB")
    #expect(InspectRenderer.time("not a time", zone: utc) == "not a time")
    #expect(InspectRenderer.time("2026-10-13T08:26:15Z", zone: TimeZone(identifier: "Asia/Tokyo")!) == "2026-10-13 17:26:15 JST")
    #expect(InspectRenderer.labeled(title: "t", [("empty", [])]) == ["t", "  empty      none"])
}

@Test func aLabelLongerThanTheColumnIsNeverCut() {
    let lines = InspectRenderer.labeled(title: "t", [(label: "template", lines: ["github v1"]),
                                                     (label: "repositories", lines: ["app"])])
    #expect(lines[1] == "  template   github v1")
    #expect(lines[2] == "  repositories app")
}

// W18: versions, the audit copy and what a new VM would get, exactly.
private func systemReport(
    cli: String = "0.1.0-preview.16", manager: String = "0.1.0-preview.16", accepting: Bool = true,
    reason: String? = nil, dropped: Any = NSNull(), pressure: String = "normal"
) -> [String: Any] {
    let gib: Int64 = 1 << 30, mib: Int64 = 1 << 20
    return [
        "cli": ["version": cli],
        "installation": ["verified": true, "executable": "/x/versions/\(manager)/koala-manager"],
        "manager": ["serverBuild": "koala-manager", "version": manager,
                    "retention": ["auditHours": 720, "completedLogHours": 24]],
        "status": [
            "version": manager, "sampledAt": "2026-10-28T06:00:00Z",
            "auditCopy": ["destination": "the unified log (dev.koala, audit)", "behind": 0, "droppedLines": dropped],
            "admission": [
                "available": true, "acceptingNewVMs": accepting, "reason": reason ?? NSNull(), "runningVMs": 2,
                "memory": ["physicalBytes": 32 * gib, "hostReserveBytes": 6_871_947_673,
                           "reservedBytes": 1408 * mib, "availableBytes": 32 * gib - 6_871_947_673 - 1408 * mib,
                           "pressure": pressure, "pressureSource": "macOS memory pressure",
                           "leanOverheadBytes": 192 * mib, "fullOverheadBytes": 256 * mib],
                "disk": ["capacityBytes": 926 * gib, "freeBytes": 33 * gib, "hostReserveBytes": 18_966_000_000,
                         "promisedBytes": 2 * gib, "availableBytes": 33 * gib - 18_966_000_000 - 2 * gib],
            ] as [String: Any],
        ] as [String: Any],
    ]
}

@Test func systemInfoExplainsWhatANewVMWouldGet() {
    let lines = InspectRenderer.systemInfo(systemReport())
    #expect(lines == [
        "koala",
        "  version    0.1.0-preview.16",
        "  install    verified, /x/versions/0.1.0-preview.16/koala-manager",
        "  manager    running, build koala-manager",
        "  events     kept 30 days",
        "  audit copy the unified log (dev.koala, audit), up to date; drops aren't reported by macOS",
        "  new VMs    accepted (2 running)",
        "  memory     24.2 GiB free for new VMs: 32 GiB, less 6.4 GiB kept for the system",
        "             and 1.4 GiB reserved by running VMs",
        "             a new VM needs its memory plus 192 MiB (lean) or 256 MiB (full)",
        "  disk       13.3 GiB free for new VMs: 33 GiB free, less 17.7 GiB kept free",
        "             and 2 GiB promised to running VMs",
    ])
    #expect(lines.allSatisfy { $0.count <= 100 })
}

@Test func systemInfoSaysWhyNewVMsAreRefusedAndWhatFixesIt() {
    let disk = InspectRenderer.systemInfo(systemReport(
        accepting: false, reason: "free disk space is at or below Koala's reserve"))
    #expect(disk.contains("  new VMs    refused: free disk space is at or below Koala's reserve"))
    #expect(disk.contains(
        "             to fix: free disk space, or remove images (koala image prune) or VMs (koala rm VM)"))
    let low = InspectRenderer.systemInfo(systemReport(accepting: false, reason:
        "free disk space is too low for the space already promised to running VMs and preparations"))
    #expect(low.contains("  new VMs    refused: free disk space is too low for the space already promised to running VMs and"))
    #expect(low.contains("             preparations"))
    let memory = InspectRenderer.systemInfo(systemReport(
        accepting: false, reason: "macOS memory pressure is warning", pressure: "warning"))
    #expect(memory.contains("             to fix: close other apps, or stop a VM you don't need (koala stop VM)"))
    #expect(memory.contains("             macOS memory pressure is warning"))
    #expect((disk + memory + low).allSatisfy { $0.count <= 100 })
}

@Test func systemInfoNamesVersionsDropsAndOlderManagers() {
    let older = InspectRenderer.systemInfo(systemReport(manager: "0.1.0-preview.15"))
    #expect(older[1] == "  version    0.1.0-preview.16 (manager 0.1.0-preview.15: restart it to use the new version)")
    #expect(InspectRenderer.systemInfo(systemReport(cli: "dev", manager: "0.0.0-test"))[1]
            == "  version    dev (manager 0.0.0-test)")
    let linux = InspectRenderer.systemInfo(systemReport(dropped: 2))
    #expect(linux.contains { $0.hasSuffix("up to date; 2 lines dropped") })
    #expect(InspectRenderer.systemInfo(systemReport(dropped: 0)).contains { $0.hasSuffix("; none dropped") })
    var noStatus = systemReport(); noStatus["status"] = NSNull()
    #expect(InspectRenderer.systemInfo(noStatus).last == "  capacity   not available from this manager")
    var unmeasured = systemReport()
    unmeasured["status"] = ["admission": ["available": false, "reason": "the host could not be measured (stale)"]]
    #expect(InspectRenderer.systemInfo(unmeasured).last == "  new VMs    unknown: the host could not be measured (stale)")
}
