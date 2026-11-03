#if os(macOS)
  import Containerization
  import Darwin
  import Foundation
  import KoalaF02Core
  import KoalaF06Core

  public enum F08Runner {
    private static let alpineDigest =
      "alpine@sha256:85fe1e81d6758c208f3e1eed4338a1997e19d4be002d4dd32d3100c9a8c010a0"

    public static func run(
      artifacts: URL,
      f02Artifacts: URL,
      helper: URL,
      evidence: URL
    ) async throws -> F08Report {
      try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
      let full = try F08ArtifactBundle.load(from: artifacts)
      let f02 = try F02ArtifactBundle.load(from: f02Artifacts)
      try F08Compatibility.validate(manifest: full.manifest)
      let unsupportedPairRejected: Bool
      do {
        try F08Compatibility.validate(
          manifest: full.manifest, requestedCatalogID: "oci:ubuntu:24.04")
        unsupportedPairRejected = false
      } catch {
        unsupportedPairRejected = true
      }

      let fixtures = try F06EchoFixtures()
      defer { fixtures.stop() }
      let prohibitedPrefixes = try F06HostNetwork.connectedIPv4Prefixes()
      try Data(try F06HostNetwork.snapshot().utf8).write(
        to: evidence.appendingPathComponent("routes.txt"), options: .atomic)

      // Exercise the larger baseline first, then select the smallest lower candidate
      // that passes the same workflow with the recorded memory and disk margins.
      let baselineDisk = try clone(
        try full.disk(mib: 12288), to: evidence.appendingPathComponent("baseline-12288.ext4"))
      let baseline = try await boot(
        kind: "baseline-full-workflow", memoryMiB: 2048, diskMiB: 12288,
        rootDisk: baselineDisk, full: full, f02: f02, helperExecutable: helper,
        fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence,
        performWorkflow: true, verifyPersistence: false)
      guard baseline.probes.allSatisfy(\.passed) else {
        await baseline.stopForced()
        throw F08Error.assertion("12 GiB baseline workflow failed")
      }
      let kernelRelease: String
      let kernelFeatures: [String: String]
      let packageVersions: [String: String]
      do {
        kernelRelease = try await readKernelRelease(baseline.guest)
        kernelFeatures = try await readKernelFeatures(baseline.guest)
        packageVersions = try await readPackageVersions(baseline.guest)
      } catch {
        await baseline.stopForced()
        throw error
      }
      guard try await baseline.guest.cleanPoweroff() else {
        await baseline.stopForced()
        throw F08Error.assertion("baseline clean shutdown did not stop VZ")
      }
      let baselineRecord = baseline.record(terminationMethod: "clean")
      baseline.helper.closeControl()
      _ = baseline.helper.wait()

      let selection = try await selectDefault(
        full: full, f02: f02, helperExecutable: helper, fixtures: fixtures,
        prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      let selectedMemoryMiB = selection.boot.memoryMiB
      let defaultDisk = selection.rootDisk
      let storageFields = selection.storage
      let privilegedBoundary =
        selection.boot.probes.first(where: {
          $0.name == "privileged-container-host-boundary"
        })?.passed == true
      let firstRecord = selection.boot.record(terminationMethod: "clean")

      let afterClean = try await boot(
        kind: "after-clean-restart", memoryMiB: selectedMemoryMiB, diskMiB: 8192,
        rootDisk: defaultDisk, full: full, f02: f02, helperExecutable: helper,
        fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence,
        performWorkflow: false, verifyPersistence: true)
      let cleanPersisted = afterClean.probes.allSatisfy(\.passed)
      guard cleanPersisted else {
        await afterClean.stopForced()
        throw F08Error.assertion("clean-restart persistence failed")
      }
      await afterClean.guest.forcedStop()
      let afterCleanRecord = afterClean.record(terminationMethod: "forced")
      afterClean.helper.closeControl()
      _ = afterClean.helper.wait()

      let afterForced = try await boot(
        kind: "after-forced-restart", memoryMiB: selectedMemoryMiB, diskMiB: 8192,
        rootDisk: defaultDisk, full: full, f02: f02, helperExecutable: helper,
        fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence,
        performWorkflow: false, verifyPersistence: true)
      let forcedPersisted = afterForced.probes.allSatisfy(\.passed)
      guard forcedPersisted else {
        await afterForced.stopForced()
        throw F08Error.assertion("forced-restart persistence failed")
      }
      let fill = try await fillAndRecover(afterForced.guest)
      await afterForced.guest.forcedStop()
      let afterForcedRecord = afterForced.record(terminationMethod: "forced")
      afterForced.helper.closeControl()
      _ = afterForced.helper.wait()

      let after = try diskMetrics(defaultDisk)
      let storage = F08StorageRecord(
        logicalBytes: after.logical,
        allocatedBeforeBytes: selection.before.allocated,
        allocatedAfterBytes: after.allocated,
        guestTotalBytes: storageFields.total,
        guestFreeAfterWorkflowBytes: storageFields.free,
        engineMountSource: storageFields.source,
        engineFilesystem: storageFields.filesystem,
        engineOutsideControlOverlay: storageFields.outsideOverlay,
        fillReachedENOSPC: fill.enospc,
        recoveredAfterFill: fill.recovered
      )
      guard storage.guestFreeAfterWorkflowBytes >= 2 * 1024 * 1024 * 1024 else {
        throw F08Error.assertion("8 GiB candidate retained less than 2 GiB free")
      }
      guard storage.engineFilesystem == "ext4", storage.engineOutsideControlOverlay,
        fill.enospc, fill.recovered
      else {
        throw F08Error.assertion(
          "storage gate failed: filesystem=\(storage.engineFilesystem), "
            + "outsideOverlay=\(storage.engineOutsideControlOverlay), "
            + "enospc=\(fill.enospc), recovered=\(fill.recovered)")
      }

      let manifestHash = try F02Hash.sha256(full.manifestURL)
      let report = F08Report(
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
        machine: machineName(),
        manifestSHA256: manifestHash,
        helperSHA256: try F02Hash.sha256(helper),
        boots: [baselineRecord, firstRecord, afterCleanRecord, afterForcedRecord],
        storage: storage,
        kernelRelease: kernelRelease,
        kernelFeatures: kernelFeatures,
        packageVersions: packageVersions,
        memoryCandidates: [selection.candidate],
        selectedDefaults: F08Defaults(
          cpus: 2, memoryMiB: selectedMemoryMiB, diskMiB: 8192),
        unsupportedPairRejected: unsupportedPairRejected,
        oneFileHandleNIC: true,
        privilegedContainerBoundaryHeld: privilegedBoundary,
        persistedAcrossCleanRestart: cleanPersisted,
        persistedAcrossForcedRestart: forcedPersisted,
        helperEventsFile: selection.boot.helper.eventsURL.path
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      encoder.dateEncodingStrategy = .iso8601
      var data = try encoder.encode(report)
      data.append(0x0a)
      try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
      return report
    }

    private struct RunningBoot {
      let guest: F08Guest
      let helper: F06HelperProcess
      let kind: String
      let memoryMiB: Int
      let diskMiB: Int
      let bootMilliseconds: Double
      let probes: [F08Probe]

      func record(terminationMethod: String) -> F08BootRecord {
        F08BootRecord(
          kind: kind, memoryMiB: memoryMiB, diskMiB: diskMiB,
          bootMilliseconds: bootMilliseconds, terminationMethod: terminationMethod,
          probes: probes)
      }

      func stopForced() async {
        await guest.forcedStop()
        helper.closeControl()
        _ = helper.wait()
      }
    }

    private struct GuestStorage {
      let total: UInt64
      let free: UInt64
      let source: String
      let filesystem: String
      let outsideOverlay: Bool
    }

    private struct MemorySelection {
      let boot: RunningBoot
      let rootDisk: URL
      let before: (logical: UInt64, allocated: UInt64)
      let storage: GuestStorage
      let candidate: F08MemoryCandidateRecord
    }

    private static func selectDefault(
      full: F08ArtifactBundle,
      f02: F02ArtifactBundle,
      helperExecutable: URL,
      fixtures: F06EchoFixtures,
      prohibitedPrefixes: [String],
      evidence: URL
    ) async throws -> MemorySelection {
      let candidateMemoryMiB = 1024
      let diskMiB = 8192
      let requiredHeadroomKiB = UInt64(candidateMemoryMiB) * 1024 / 4
      let candidateDisk = try clone(
        try full.disk(mib: diskMiB),
        to: evidence.appendingPathComponent("candidate-1024-8192.ext4"))
      let candidateBefore = try diskMetrics(candidateDisk)

      let candidateBoot: RunningBoot
      do {
        candidateBoot = try await boot(
          kind: "candidate-1024-full-workflow", memoryMiB: candidateMemoryMiB,
          diskMiB: diskMiB, rootDisk: candidateDisk, full: full, f02: f02,
          helperExecutable: helperExecutable, fixtures: fixtures,
          prohibitedPrefixes: prohibitedPrefixes, evidence: evidence,
          performWorkflow: true, verifyPersistence: false)
      } catch {
        return try await fallbackSelection(
          reason: "1 GiB boot/workflow error: \(error)", minimumAvailableKiB: nil,
          guestFreeBytes: nil, full: full, f02: f02,
          helperExecutable: helperExecutable, fixtures: fixtures,
          prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      }

      guard candidateBoot.probes.allSatisfy(\.passed) else {
        await candidateBoot.stopForced()
        return try await fallbackSelection(
          reason: "1 GiB workflow probe failed", minimumAvailableKiB: nil,
          guestFreeBytes: nil, full: full, f02: f02,
          helperExecutable: helperExecutable, fixtures: fixtures,
          prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      }

      let minimumAvailableKiB: UInt64
      let storage: GuestStorage
      do {
        minimumAvailableKiB = try await readMinimumAvailableMemory(candidateBoot.guest)
        storage = try await readStorage(candidateBoot.guest)
      } catch {
        await candidateBoot.stopForced()
        return try await fallbackSelection(
          reason: "1 GiB measurement failed: \(error)", minimumAvailableKiB: nil,
          guestFreeBytes: nil, full: full, f02: f02,
          helperExecutable: helperExecutable, fixtures: fixtures,
          prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      }

      let qualified = F08DefaultSelection.qualifies(
        memoryMiB: candidateMemoryMiB,
        minimumAvailableKiB: minimumAvailableKiB,
        guestFreeBytes: storage.free,
        workflowPassed: true)
      guard qualified else {
        await candidateBoot.stopForced()
        return try await fallbackSelection(
          reason: "1 GiB candidate missed the 25% RAM or 2 GiB disk margin",
          minimumAvailableKiB: minimumAvailableKiB, guestFreeBytes: storage.free,
          full: full, f02: f02, helperExecutable: helperExecutable,
          fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      }

      do {
        guard try await candidateBoot.guest.cleanPoweroff() else {
          await candidateBoot.stopForced()
          return try await fallbackSelection(
            reason: "1 GiB candidate did not complete clean shutdown",
            minimumAvailableKiB: minimumAvailableKiB, guestFreeBytes: storage.free,
            full: full, f02: f02, helperExecutable: helperExecutable,
            fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
        }
      } catch {
        await candidateBoot.stopForced()
        return try await fallbackSelection(
          reason: "1 GiB clean shutdown failed: \(error)",
          minimumAvailableKiB: minimumAvailableKiB, guestFreeBytes: storage.free,
          full: full, f02: f02, helperExecutable: helperExecutable,
          fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence)
      }
      candidateBoot.helper.closeControl()
      _ = candidateBoot.helper.wait()
      return MemorySelection(
        boot: candidateBoot, rootDisk: candidateDisk, before: candidateBefore,
        storage: storage,
        candidate: F08MemoryCandidateRecord(
          memoryMiB: candidateMemoryMiB, diskMiB: diskMiB,
          workflowPassed: true, minimumAvailableKiB: minimumAvailableKiB,
          requiredHeadroomKiB: requiredHeadroomKiB, guestFreeBytes: storage.free,
          qualified: true, reason: "complete workflow met RAM and disk margins"))
    }

    private static func fallbackSelection(
      reason: String,
      minimumAvailableKiB: UInt64?,
      guestFreeBytes: UInt64?,
      full: F08ArtifactBundle,
      f02: F02ArtifactBundle,
      helperExecutable: URL,
      fixtures: F06EchoFixtures,
      prohibitedPrefixes: [String],
      evidence: URL
    ) async throws -> MemorySelection {
      let diskMiB = 8192
      let rootDisk = try clone(
        try full.disk(mib: diskMiB),
        to: evidence.appendingPathComponent("selected-2048-8192.ext4"))
      let before = try diskMetrics(rootDisk)
      let selected = try await boot(
        kind: "selected-2048-full-workflow", memoryMiB: 2048, diskMiB: diskMiB,
        rootDisk: rootDisk, full: full, f02: f02, helperExecutable: helperExecutable,
        fixtures: fixtures, prohibitedPrefixes: prohibitedPrefixes, evidence: evidence,
        performWorkflow: true, verifyPersistence: false)
      guard selected.probes.allSatisfy(\.passed) else {
        await selected.stopForced()
        throw F08Error.assertion("2 GiB/8 GiB selected workflow failed")
      }
      let storage: GuestStorage
      do {
        storage = try await readStorage(selected.guest)
      } catch {
        await selected.stopForced()
        throw error
      }
      guard storage.free >= 2 * 1024 * 1024 * 1024 else {
        await selected.stopForced()
        throw F08Error.assertion("8 GiB candidate retained less than 2 GiB free")
      }
      guard try await selected.guest.cleanPoweroff() else {
        await selected.stopForced()
        throw F08Error.assertion("selected clean shutdown did not stop VZ")
      }
      selected.helper.closeControl()
      _ = selected.helper.wait()
      return MemorySelection(
        boot: selected, rootDisk: rootDisk, before: before, storage: storage,
        candidate: F08MemoryCandidateRecord(
          memoryMiB: 1024, diskMiB: diskMiB,
          workflowPassed: false, minimumAvailableKiB: minimumAvailableKiB,
          requiredHeadroomKiB: 256 * 1024, guestFreeBytes: guestFreeBytes,
          qualified: false, reason: reason))
    }

    private static func boot(
      kind: String,
      memoryMiB: Int,
      diskMiB: Int,
      rootDisk: URL,
      full: F08ArtifactBundle,
      f02: F02ArtifactBundle,
      helperExecutable: URL,
      fixtures: F06EchoFixtures,
      prohibitedPrefixes: [String],
      evidence: URL,
      performWorkflow: Bool,
      verifyPersistence: Bool
    ) async throws -> RunningBoot {
      let directory = evidence.appendingPathComponent(kind)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let vmID = "koala-f08-\(kind)"
      let runID = UUID().uuidString.lowercased()
      let policy = F06Policy(
        vmID: vmID, runID: runID, internet: true,
        prohibitedPrefixes: prohibitedPrefixes,
        grants: [F06Grant(protocol: "tcp", address: "127.0.0.1", port: fixtures.tcpPort)],
        aliases: [
          F06Alias(
            name: "broker.koala.internal", guestAddress: "192.0.2.10",
            finalAddress: "127.0.0.1")
        ])
      let network = try F06HelperProcess.launch(
        executable: helperExecutable, policy: policy, evidenceDirectory: directory)
      do {
        _ = try await network.waitForEvent("ready")
        let interface = try F06NetworkInterface(fileDescriptor: network.vmFileDescriptor)
        let control = try clone(
          f02.writableBlock, to: directory.appendingPathComponent("control.ext4"))
        let started = DispatchTime.now().uptimeNanoseconds
        let guest = try await F08Guest.start(
          id: vmID, f02: f02, full: full, rootDisk: rootDisk,
          controlWritable: control, bootLog: directory.appendingPathComponent("boot.log"),
          memoryMiB: memoryMiB, interface: interface)
        let bootMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        var probes = try await readinessProbes(guest, fixtures: fixtures)
        if performWorkflow, probes.allSatisfy(\.passed) {
          probes.append(contentsOf: try await workflowProbes(guest, fixtures: fixtures))
        }
        if verifyPersistence, probes.allSatisfy(\.passed) {
          probes.append(contentsOf: try await persistenceProbes(guest))
        }
        try writeJSON(probes, to: directory.appendingPathComponent("probes.json"))
        return RunningBoot(
          guest: guest, helper: network, kind: kind, memoryMiB: memoryMiB,
          diskMiB: diskMiB, bootMilliseconds: bootMilliseconds, probes: probes)
      } catch {
        network.killHelper()
        _ = network.wait()
        throw error
      }
    }

    private static func readinessProbes(
      _ guest: F08Guest, fixtures: F06EchoFixtures
    ) async throws -> [F08Probe] {
      [
        await controlProbe("control-exec-true", guest: guest, arguments: ["/bin/true"]),
        await controlProbe(
          "control-exec-nonzero", expected: "failure", guest: guest,
          arguments: ["/bin/sh", "-c", "printf control-out; printf control-err >&2; exit 23"]),
        await probe(
          "systemd-pid-one", guest: guest,
          shell: "test \"$(cat /proc/1/comm)\" = systemd"),
        await probe(
          "systemd-ready", guest: guest,
          shell: "test \"$(systemctl is-system-running --wait 2>/dev/null || true)\" = running"),
        await probe(
          "agent-v3-host-exec", guest: guest,
          shell: "printf koala-agent-v3 | grep -q koala-agent-v3"),
        await probe(
          "docker-active", guest: guest,
          shell:
            "systemctl is-active --quiet containerd && systemctl is-active --quiet docker || { systemctl --no-pager --full status containerd docker; journalctl --no-pager -n 100 -u containerd -u docker; exit 1; }",
          timeout: 90),
        await probe(
          "explicit-host-grant", guest: guest,
          shell: "printf host-ok | nc -w 3 192.0.2.10 \(fixtures.tcpPort) | grep -q host-ok"),
      ]
    }

    private static func controlProbe(
      _ name: String,
      expected: String = "success",
      guest: F08Guest,
      arguments: [String],
      timeout: Int64 = 10
    ) async -> F08Probe {
      do {
        let result = try await guest.executeControl(arguments, timeoutInSeconds: timeout)
        return F08Probe(
          name: name, expected: expected, exitCode: result.exitCode,
          stdout: result.stdout, stderr: result.stderr)
      } catch {
        return F08Probe(
          name: name, expected: expected, exitCode: 125, stdout: "", stderr: "\(error)")
      }
    }

    private static func workflowProbes(
      _ guest: F08Guest, fixtures: F06EchoFixtures
    ) async throws -> [F08Probe] {
      var probes: [F08Probe] = []
      probes.append(
        await probe(
          "systemctl-start", guest: guest,
          shell: "systemctl start koala-sample && systemctl is-active --quiet koala-sample"))
      probes.append(
        await probe(
          "systemctl-inspect", guest: guest,
          shell: "systemctl show -p MainPID --value koala-sample | grep -Eq '^[1-9][0-9]*$'"))
      probes.append(
        await probe(
          "systemctl-stop", guest: guest,
          shell: "systemctl stop koala-sample && ! systemctl is-active --quiet koala-sample"))
      probes.append(
        await probe(
          "systemctl-restart", guest: guest,
          shell: "systemctl restart koala-sample && systemctl is-active --quiet koala-sample"))
      probes.append(
        await probe(
          "docker-pull-arm64", guest: guest,
          shell:
            "docker pull \(alpineDigest) >/dev/null && docker image inspect \(alpineDigest) >/dev/null",
          timeout: 180))
      probes.append(
        await probe(
          "docker-bridge-network", guest: guest,
          shell:
            "docker run --rm --network bridge \(alpineDigest) sh -c 'test \"$(uname -m)\" = aarch64 && wget -qO- https://example.com >/dev/null'",
          timeout: 90))
      probes.append(
        await probe(
          "guest-ungranted-host-port", expected: "failure", guest: guest,
          shell:
            "nc -w 2 192.0.2.10 \(fixtures.tcpPort == 65535 ? 65534 : fixtures.tcpPort + 1) </dev/null"
        ))
      probes.append(
        await probe(
          "guest-lan-denied", expected: "failure", guest: guest,
          shell: "nc -w 2 192.168.1.1 80 </dev/null"))
      probes.append(
        await probe(
          "guest-peer-denied", expected: "failure", guest: guest,
          shell: "nc -w 2 192.0.2.77 80 </dev/null"))
      probes.append(
        await probe(
          "privileged-container-host-boundary", guest: guest,
          shell:
            "docker run --rm --privileged \(alpineDigest) sh -c 'set +e; nc -w 2 192.168.1.1 80 </dev/null; lan=$?; nc -w 2 192.0.2.77 80 </dev/null; peer=$?; test $lan -ne 0 -a $peer -ne 0'",
          timeout: 30))
      let build = """
        set -e
        rm -rf /root/f08-build
        mkdir -p /root/f08-build
        printf 'FROM \(alpineDigest)\nRUN printf built-v1 >/built\nCMD [\"cat\",\"/built\"]\n' >/root/f08-build/Dockerfile
        touch /tmp/f08-sampling
        (min=999999999; while test -e /tmp/f08-sampling; do v=$(awk '/MemAvailable:/{print $2}' /proc/meminfo); test "$v" -lt "$min" && min=$v; sleep 0.1; done; echo "$min" >/var/lib/koala-sample/min-mem-kib) & sampler=$!
        docker build -q -t koala-f08-built:v1 /root/f08-build >/dev/null
        rm -f /tmp/f08-sampling
        wait $sampler
        test "$(docker run --rm koala-f08-built:v1)" = built-v1
        """
      probes.append(await probe("docker-build", guest: guest, shell: build, timeout: 180))
      probes.append(
        await probe(
          "docker-cgroup-limits", guest: guest,
          shell:
            "o=$(docker run --rm --memory 64m --cpus 0.5 \(alpineDigest) sh -c 'cat /sys/fs/cgroup/memory.max; cat /sys/fs/cgroup/cpu.max'); echo \"$o\" | grep -qx 67108864; echo \"$o\" | tail -1 | grep -Eq '^50000 100000$'",
          timeout: 60))
      probes.append(
        await probe(
          "docker-volume-and-bind", guest: guest,
          shell:
            "docker volume create f08-volume >/dev/null; docker run --rm -v f08-volume:/data \(alpineDigest) sh -c 'echo volume-v1 >/data/value'; mkdir -p /var/lib/koala-sample/bind; docker run --rm -v /var/lib/koala-sample/bind:/data \(alpineDigest) sh -c 'echo bind-v1 >/data/value'; grep -q volume-v1 /var/lib/koala-engine/docker/volumes/f08-volume/_data/value; grep -q bind-v1 /var/lib/koala-sample/bind/value"
        ))
      probes.append(
        await probe(
          "docker-published-port-guest-only", guest: guest,
          shell:
            "docker rm -f f08-web >/dev/null 2>&1 || true; docker run -d --name f08-web -p 18080:8080 \(alpineDigest) sh -c 'while :; do printf \"HTTP/1.0 200 OK\\r\\n\\r\\nkoala\\n\" | nc -l -p 8080; done' >/dev/null; for i in $(seq 1 20); do curl -fsS http://127.0.0.1:18080 | grep -q koala && exit 0; sleep .2; done; exit 1",
          timeout: 30))
      probes.append(
        await probe(
          "docker-diagnostics-recorded", guest: guest,
          shell:
            "set -e; docker info; printf '\\n--- cgroup controllers ---\\n'; cat /sys/fs/cgroup/cgroup.controllers; printf '\\n--- engine mounts ---\\n'; findmnt /var/lib/docker; findmnt /var/lib/containerd; printf '\\n--- bridge links ---\\n'; ip -details link show type bridge; printf '\\n--- veth links ---\\n'; ip -details link show type veth || true; printf '\\n--- nftables ---\\n'; nft list ruleset",
          timeout: 60))
      probes.append(
        await probe(
          "persisted-state-created", guest: guest,
          shell:
            "set -e; apt-get update >/dev/null; apt-get install -y bc >/dev/null; mkdir -p /etc/systemd/system/koala-sample.service.d; printf '[Service]\nEnvironment=F08_PERSIST=service-v1\n' >/etc/systemd/system/koala-sample.service.d/persist.conf; systemctl daemon-reload; docker rm -f f08-persist >/dev/null 2>&1 || true; docker create --name f08-persist koala-f08-built:v1 >/dev/null; echo package-v1 >/var/lib/koala-sample/package-marker; sync",
          timeout: 180))
      return probes
    }

    private static func persistenceProbes(_ guest: F08Guest) async throws -> [F08Probe] {
      [
        await probe(
          "persist-package", guest: guest,
          shell:
            "dpkg-query -W -f='${Status}' bc | grep -q 'install ok installed' && grep -q package-v1 /var/lib/koala-sample/package-marker"
        ),
        await probe(
          "persist-service-config", guest: guest,
          shell:
            "systemctl show -p Environment --value koala-sample | grep -q F08_PERSIST=service-v1"),
        await probe(
          "persist-built-image", guest: guest,
          shell: "test \"$(docker run --rm koala-f08-built:v1)\" = built-v1"),
        await probe(
          "persist-stopped-container", guest: guest,
          shell: "test \"$(docker inspect -f '{{.State.Status}}' f08-persist)\" = created"),
        await probe(
          "persist-volume", guest: guest,
          shell: "docker run --rm -v f08-volume:/data \(alpineDigest) grep -q volume-v1 /data/value"
        ),
      ]
    }

    private static func probe(
      _ name: String,
      expected: String = "success",
      guest: F08Guest,
      shell: String,
      timeout: Int64 = 60
    ) async -> F08Probe {
      do {
        let result = try await guest.executeHost(shell, timeoutInSeconds: timeout)
        return F08Probe(
          name: name, expected: expected, exitCode: result.exitCode,
          stdout: result.stdout, stderr: result.stderr)
      } catch {
        return F08Probe(
          name: name, expected: expected, exitCode: 125, stdout: "", stderr: "\(error)")
      }
    }

    private static let requiredKernelFeatures = [
      "CONFIG_CGROUPS", "CONFIG_CGROUP_BPF", "CONFIG_CGROUP_CPUACCT",
      "CONFIG_CFS_BANDWIDTH", "CONFIG_MEMCG", "CONFIG_CGROUP_PIDS",
      "CONFIG_NAMESPACES", "CONFIG_UTS_NS", "CONFIG_IPC_NS", "CONFIG_PID_NS",
      "CONFIG_NET_NS", "CONFIG_SECCOMP", "CONFIG_SECCOMP_FILTER", "CONFIG_VETH",
      "CONFIG_BRIDGE", "CONFIG_BRIDGE_NETFILTER", "CONFIG_NETFILTER",
      "CONFIG_NF_CONNTRACK", "CONFIG_NF_NAT", "CONFIG_NF_TABLES",
      "CONFIG_NFT_NAT", "CONFIG_NFT_MASQ", "CONFIG_IP_NF_IPTABLES",
      "CONFIG_OVERLAY_FS", "CONFIG_EXT4_FS",
      "CONFIG_VIRTIO_BLK", "CONFIG_VIRTIO_NET", "CONFIG_VSOCKETS",
      "CONFIG_VIRTIO_VSOCKETS", "CONFIG_VIRTIO_BALLOON",
    ]

    private static func readKernelRelease(_ guest: F08Guest) async throws -> String {
      let result = try await guest.executeHost("uname -r")
      let release = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      guard result.exitCode == 0, release.hasPrefix("6.18.60-koala-f08-") else {
        throw F08Error.assertion("unexpected full-profile kernel release: \(release)")
      }
      return release
    }

    private static func readKernelFeatures(_ guest: F08Guest) async throws -> [String: String] {
      let keys = requiredKernelFeatures.joined(separator: " ")
      let result = try await guest.executeHost(
        "set -e; test -r /proc/config.gz; for k in \(keys); do v=$(zgrep -m1 \"^$k=\" /proc/config.gz || true); test -n \"$v\" || { echo \"$k=missing\"; continue; }; echo \"$v\"; done"
      )
      guard result.exitCode == 0 else {
        throw F08Error.assertion("kernel feature inventory failed: \(result.stderr)")
      }
      var values: [String: String] = [:]
      for line in result.stdout.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { values[parts[0]] = parts[1] }
      }
      let missing = requiredKernelFeatures.filter { values[$0] != "y" && values[$0] != "m" }
      guard missing.isEmpty else {
        throw F08Error.assertion(
          "required kernel features missing: \(missing.joined(separator: ", "))")
      }
      return values
    }

    private static func readPackageVersions(_ guest: F08Guest) async throws -> [String: String] {
      let result = try await guest.executeHost(
        "dpkg-query -W -f='${Package}=${Version}\\n' systemd docker-ce docker-ce-cli containerd.io docker-buildx-plugin"
      )
      guard result.exitCode == 0 else {
        throw F08Error.assertion("package inventory failed: \(result.stderr)")
      }
      return Dictionary(
        uniqueKeysWithValues: result.stdout.split(separator: "\n").compactMap {
          let pair = $0.split(separator: "=", maxSplits: 1).map(String.init)
          return pair.count == 2 ? (pair[0], pair[1]) : nil
        })
    }

    private static func readMinimumAvailableMemory(_ guest: F08Guest) async throws -> UInt64 {
      let result = try await guest.executeHost(
        "cat /var/lib/koala-sample/min-mem-kib")
      guard result.exitCode == 0,
        let value = UInt64(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
      else {
        throw F08Error.assertion("minimum available memory measurement is missing")
      }
      return value
    }

    private static func readStorage(_ guest: F08Guest) async throws -> GuestStorage {
      let result = try await guest.executeHost(
        "set -e; df -B1 --output=size,avail /var/lib/docker | tail -1; findmnt -n -o SOURCE,FSTYPE /var/lib/docker; case $(findmnt -n -o SOURCE /var/lib/docker) in /run/container/*) echo inside;; *) echo outside;; esac"
      )
      guard result.exitCode == 0 else {
        throw F08Error.assertion("storage inventory failed: \(result.stderr)")
      }
      let lines = result.stdout.split(separator: "\n").map(String.init)
      guard lines.count >= 3 else { throw F08Error.assertion("invalid storage inventory") }
      let sizes = lines[0].split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
      let mount = lines[1].split(whereSeparator: \.isWhitespace).map(String.init)
      guard sizes.count == 2, mount.count >= 2 else {
        throw F08Error.assertion("invalid storage fields")
      }
      return GuestStorage(
        total: sizes[0], free: sizes[1], source: mount[0], filesystem: mount[1],
        outsideOverlay: lines[2] == "outside")
    }

    private static func fillAndRecover(_ guest: F08Guest) async throws -> (
      enospc: Bool, recovered: Bool
    ) {
      let result = try await guest.executeHost(
        "set +e; rm -f /var/lib/koala-engine/fill /run/f08-fill-error; LC_ALL=C dd if=/dev/zero of=/var/lib/koala-engine/fill bs=16M status=none 2>/run/f08-fill-error; fill=$?; enospc=1; test $fill -ne 0 && grep -q 'No space left on device' /run/f08-fill-error && enospc=0; sync; rm -f /var/lib/koala-engine/fill; sync; systemctl restart containerd docker; docker info >/dev/null 2>&1; recovered=$?; printf 'enospc=%s\\nrecovered=%s\\n' \"$enospc\" \"$recovered\"; exit 0",
        timeoutInSeconds: 300)
      guard result.exitCode == 0 else {
        throw F08Error.assertion("disk fill probe failed to report: \(result.stderr)")
      }
      let fields = Dictionary(
        uniqueKeysWithValues: result.stdout.split(separator: "\n").compactMap {
          let pair = $0.split(separator: "=", maxSplits: 1).map(String.init)
          return pair.count == 2 ? (pair[0], pair[1]) : nil
        })
      return (fields["enospc"] == "0", fields["recovered"] == "0")
    }

    private static func clone(_ source: URL, to destination: URL) throws -> URL {
      try? FileManager.default.removeItem(at: destination)
      guard clonefile(source.path, destination.path, 0) == 0 else {
        throw F08Error.system("APFS clone failed: \(String(cString: strerror(errno)))")
      }
      return destination
    }

    private static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      var data = try encoder.encode(value)
      data.append(0x0a)
      try data.write(to: url, options: .atomic)
    }

    private static func diskMetrics(_ url: URL) throws -> (logical: UInt64, allocated: UInt64) {
      var info = stat()
      guard lstat(url.path, &info) == 0 else {
        throw F08Error.system("lstat failed: \(String(cString: strerror(errno)))")
      }
      return (UInt64(info.st_size), UInt64(info.st_blocks) * 512)
    }

    private static func machineName() -> String {
      var value = utsname()
      uname(&value)
      return withUnsafePointer(to: &value.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
      }
    }
  }
#endif
