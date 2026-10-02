#if os(macOS)
  import Darwin
  import Foundation
  import KoalaF02Core
  import KoalaF06Core

  public enum F09Runner {
    public static func run(
      artifactDirectory: URL, evidenceDirectory: URL, workerExecutable: URL,
      networkProbeExecutable: URL, extractorExecutable: URL,
      networkHelperExecutable: URL, keychainPath: String,
      keychainService: String, keychainAccount: String
    ) async throws -> F09Report {
      let fm = FileManager.default
      try fm.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
      let fixture = evidenceDirectory.appendingPathComponent("fixture")
      let vmB = fixture.appendingPathComponent("vm-b")
      let managerState = fixture.appendingPathComponent("manager")
      let readOnly = fixture.appendingPathComponent("share-ro")
      let writable = fixture.appendingPathComponent("share-rw")
      let staging = fixture.appendingPathComponent("staging")
      for directory in [fixture, vmB, managerState, readOnly, writable, staging] {
        try fm.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
      }
      let vmBSentinel = vmB.appendingPathComponent("sentinel.txt")
      let managerSentinel = managerState.appendingPathComponent("reconnect.secret")
      let roMarker = readOnly.appendingPathComponent("marker.txt")
      let networkAllowed = fixture.appendingPathComponent("network-allowed.txt")
      try Data("vm-b-secret\n".utf8).write(to: vmBSentinel)
      try Data("manager-secret\n".utf8).write(to: managerSentinel)
      try Data("f09-ro\n".utf8).write(to: roMarker)
      try Data("network-probe-marker\n".utf8).write(to: networkAllowed)
      try fm.createSymbolicLink(
        at: readOnly.appendingPathComponent("escape"), withDestinationURL: vmBSentinel)
      try fm.createSymbolicLink(
        at: writable.appendingPathComponent("escape"), withDestinationURL: managerSentinel)

      let reconnectCanary = open(managerSentinel.path, O_RDONLY | O_CLOEXEC)
      var controlCanary: [Int32] = [-1, -1]
      guard reconnectCanary >= 0 else {
        throw F09Error.system("create parent descriptor canaries", errno)
      }
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &controlCanary) == 0 else {
        close(reconnectCanary)
        throw F09Error.system("create parent descriptor canaries", errno)
      }
      defer {
        close(reconnectCanary)
        close(controlCanary[0])
        close(controlCanary[1])
      }
      try F09Spawner.markCloseOnExec(controlCanary[0])
      try F09Spawner.markCloseOnExec(controlCanary[1])

      let fixtures = try F06EchoFixtures()
      defer { fixtures.stop() }
      let positiveControls = controls(
        paths: [vmBSentinel.path, managerSentinel.path], port: fixtures.tcpPort,
        keychainPath: keychainPath, service: keychainService, account: keychainAccount)
      guard positiveControls.allSatisfy(\.passed) else {
        throw F09Error.assertion("one or more positive controls failed")
      }

      let network = try runAuthorityProbe(
        executable: networkProbeExecutable, role: "koala-net", allowedFile: networkAllowed,
        allowedMarker: "network-probe-marker", forbidden: [vmBSentinel.path, managerSentinel.path],
        loopbackPort: fixtures.tcpPort, network: "allowed", keychainPath: keychainPath,
        service: keychainService, account: keychainAccount, evidenceDirectory: evidenceDirectory)
      let networkDescriptors = Set(network.openDescriptors)
      guard network.probes.allSatisfy(\.passed),
        networkDescriptors.isSubset(of: Set([0, 1, 2, 4])),
        Set([1, 2, 4]).isSubset(of: networkDescriptors)
      else {
        throw F09Error.assertion("network authority or descriptor probe failed")
      }

      let extractor = try runExtractor(
        executable: extractorExecutable, staging: staging,
        forbidden: [vmBSentinel.path, managerSentinel.path], loopbackPort: fixtures.tcpPort,
        keychainPath: keychainPath, service: keychainService, account: keychainAccount,
        evidenceDirectory: evidenceDirectory)
      guard extractor.role.probes.allSatisfy(\.passed),
        extractor.written == ["nested/result.txt"],
        try String(contentsOf: staging.appendingPathComponent("nested/result.txt"), encoding: .utf8)
          == "extracted-f09"
      else { throw F09Error.assertion("extractor authority or output probe failed") }

      let bundle = try F02ArtifactBundle.load(from: artifactDirectory)
      let first = try await runWorkerSession(
        name: "first", bundle: bundle, evidenceDirectory: evidenceDirectory,
        workerExecutable: workerExecutable, networkHelperExecutable: networkHelperExecutable,
        fixtures: fixtures, readOnly: readOnly, writable: writable,
        forbidden: [vmBSentinel.path, managerSentinel.path], keychainPath: keychainPath,
        service: keychainService, account: keychainAccount)
      guard first.report.probes.allSatisfy(\.passed), first.report.vmBooted,
        first.report.vsockControlWorked, first.report.virtioFSWorked,
        Set(first.report.openDescriptors).isSubset(of: Set(0...12))
      else { throw F09Error.assertion("first sandboxed worker probe failed") }
      guard try String(
        contentsOf: writable.appendingPathComponent("from-guest.txt"), encoding: .utf8)
        == "f09-rw"
      else { throw F09Error.assertion("guest writable share output missing") }

      try fm.removeItem(at: writable.appendingPathComponent("from-guest.txt"))
      let second = try await runWorkerSession(
        name: "second", bundle: bundle, evidenceDirectory: evidenceDirectory,
        workerExecutable: workerExecutable, networkHelperExecutable: networkHelperExecutable,
        fixtures: fixtures, readOnly: readOnly, writable: writable,
        forbidden: [vmBSentinel.path, managerSentinel.path], keychainPath: keychainPath,
        service: keychainService, account: keychainAccount)
      guard second.report.probes.allSatisfy(\.passed), second.report.vmBooted else {
        throw F09Error.assertion("fresh sandboxed worker session failed")
      }

      let binaries = [
        "worker": workerExecutable, "networkProbe": networkProbeExecutable,
        "extractor": extractorExecutable, "networkHelper": networkHelperExecutable,
      ]
      let hashes = try Dictionary(uniqueKeysWithValues: binaries.map { key, url in
        (key, try F02Hash.sha256(url))
      })
      return F09Report(
        worker: first.report, network: network, extractor: extractor.role,
        positiveControls: positiveControls, helperEOFRevoked: first.helperExited,
        freshSessionUsedNewDescriptors: first.packetIdentity != second.packetIdentity,
        parentCanariesHeldAcrossSpawns:
          fcntl(reconnectCanary, F_GETFD) >= 0 && fcntl(controlCanary[0], F_GETFD) >= 0
          && fcntl(controlCanary[1], F_GETFD) >= 0,
        binarySHA256: hashes,
        workerCandidates: [
          "AppSandbox-inherited-descriptors":
            "rejected: Virtualization XPC resolves inherited VirtioFS directory as ENOTDIR",
          "Seatbelt-per-run": "passed: exact per-run profile on macOS 26",
        ],
        workerProfileSHA256: ["first": first.profileSHA256, "second": second.profileSHA256])
    }

    private static func controls(
      paths: [String], port: UInt16, keychainPath: String, service: String,
      account: String
    ) -> [F09Probe] {
      var probes = paths.enumerated().map { index, path in
        let result = F09Authority.directRead(path: path)
        return F09Probe(
          name: "control-file-\(index)", expected: "allowed",
          actual: result.success ? "allowed" : "denied", detail: result.detail)
      }
      let network = F09Authority.connectLoopback(port: port)
      probes.append(F09Probe(
        name: "control-loopback", expected: "allowed",
        actual: network.success ? "allowed" : "denied", detail: network.detail))
      let keychain = F09Authority.keychainRead(
        path: keychainPath, service: service, account: account)
      probes.append(F09Probe(
        name: "control-keychain", expected: "allowed",
        actual: keychain.success ? "allowed" : "denied", detail: keychain.detail))
      return probes
    }

    private static func runAuthorityProbe(
      executable: URL, role: String, allowedFile: URL, allowedMarker: String,
      forbidden: [String], loopbackPort: UInt16, network: String,
      keychainPath: String, service: String, account: String, evidenceDirectory: URL
    ) throws -> F09RoleReport {
      let input = open(allowedFile.path, O_RDONLY | O_CLOEXEC)
      let outputURL = evidenceDirectory.appendingPathComponent("network-probe.json")
      let errorURL = evidenceDirectory.appendingPathComponent("network-probe.stderr.log")
      let output = open(outputURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      let error = open(errorURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard input >= 0, output >= 0, error >= 0 else {
        throw F09Error.system("open network probe fixture", errno)
      }
      defer { close(input); close(output); close(error) }
      var arguments = [
        "probe", "--role", role, "--allowed-fd", "4", "--allowed-marker", allowedMarker,
        "--loopback-port", String(loopbackPort), "--network", network,
        "--keychain", keychainPath, "--keychain-service", service,
        "--keychain-account", account,
      ]
      for path in forbidden { arguments += ["--forbidden", path] }
      let result = try F09Spawner.run(
        executable: executable, arguments: arguments, descriptors: [(input, 4)],
        stdout: output, stderr: error,
        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"])
      guard exitedNormally(result.status), exitCode(result.status) == 0 else {
        throw F09Error.assertion("network authority probe exited abnormally")
      }
      return try F09JSON.decoder.decode(F09RoleReport.self, from: Data(contentsOf: outputURL))
    }

    private static func runExtractor(
      executable: URL, staging: URL, forbidden: [String], loopbackPort: UInt16,
      keychainPath: String, service: String, account: String, evidenceDirectory: URL
    ) throws -> F09ExtractionReport {
      let archiveURL = evidenceDirectory.appendingPathComponent("archive.json")
      try F09JSON.encoder.encode([
        F09Extractor.Entry(path: "nested/result.txt", contents: "extracted-f09")
      ]).write(to: archiveURL)
      let input = open(archiveURL.path, O_RDONLY | O_CLOEXEC)
      let planURL = evidenceDirectory.appendingPathComponent("extractor-plan.json")
      let planOutput = open(planURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      let planErrorURL = evidenceDirectory.appendingPathComponent("extractor-plan.stderr.log")
      let planError = open(planErrorURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard input >= 0, planOutput >= 0, planError >= 0 else {
        throw F09Error.system("open extractor plan fixture", errno)
      }
      defer { close(input); close(planOutput); close(planError) }
      let planResult = try F09Spawner.run(
        executable: executable, arguments: ["extract-plan", "--input-fd", "3"],
        descriptors: [(input, 3)], stdout: planOutput, stderr: planError,
        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"])
      guard exitedNormally(planResult.status), exitCode(planResult.status) == 0 else {
        throw F09Error.assertion("extractor planning pass exited abnormally")
      }
      let plan = try F09JSON.decoder.decode([String].self, from: Data(contentsOf: planURL))
      guard plan == ["nested/result.txt"] else {
        throw F09Error.assertion("extractor returned an unexpected plan")
      }
      let nested = staging.appendingPathComponent("nested")
      try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
      let destination = nested.appendingPathComponent("result.txt")
      let destinationFD = open(
        destination.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      let outputURL = evidenceDirectory.appendingPathComponent("extractor-report.json")
      let errorURL = evidenceDirectory.appendingPathComponent("extractor.stderr.log")
      let output = open(outputURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      let error = open(errorURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard destinationFD >= 0, output >= 0, error >= 0 else {
        throw F09Error.system("open extractor fixture", errno)
      }
      defer { close(destinationFD); close(output); close(error) }
      var arguments = [
        "extract-write", "--input-fd", "3", "--output", "nested/result.txt=4",
        "--loopback-port", String(loopbackPort), "--keychain", keychainPath,
        "--keychain-service", service, "--keychain-account", account,
      ]
      for path in forbidden { arguments += ["--forbidden", path] }
      let result = try F09Spawner.run(
        executable: executable, arguments: arguments,
        descriptors: [(input, 3), (destinationFD, 4)], stdout: output, stderr: error,
        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"])
      guard exitedNormally(result.status), exitCode(result.status) == 0 else {
        throw F09Error.assertion("extractor exited abnormally")
      }
      return try F09JSON.decoder.decode(
        F09ExtractionReport.self, from: Data(contentsOf: outputURL))
    }

    private static func runWorkerSession(
      name: String, bundle: F02ArtifactBundle, evidenceDirectory: URL,
      workerExecutable: URL, networkHelperExecutable: URL, fixtures: F06EchoFixtures,
      readOnly: URL, writable: URL, forbidden: [String], keychainPath: String,
      service: String, account: String
    ) async throws -> (
      report: F09WorkerReport, packetIdentity: String, helperExited: Bool,
      profileSHA256: String
    ) {
      let directory = evidenceDirectory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let temporary = directory.appendingPathComponent("worker-tmp")
      try FileManager.default.createDirectory(
        at: temporary, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let policy = F06Policy(
        vmID: "koala-f09-\(name)", runID: UUID().uuidString.lowercased(), internet: false,
        prohibitedPrefixes: try F06HostNetwork.connectedIPv4Prefixes(),
        grants: [F06Grant(protocol: "tcp", address: "127.0.0.1", port: fixtures.tcpPort)],
        aliases: [F06Alias(
          name: "broker.koala.internal", guestAddress: "192.0.2.10",
          finalAddress: "127.0.0.1")])
      let session = try F09NetworkSession.launch(
        executable: networkHelperExecutable, policy: policy, evidenceDirectory: directory)
      try await session.waitForReady()
      let writableDisk = directory.appendingPathComponent("writable.ext4")
      guard copyfile(
        bundle.writableBlock.path, writableDisk.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0
      else { throw F09Error.system("clone writable disk", errno) }

      let bootLog = directory.appendingPathComponent("boot.log")
      let resourcePaths = [
        bundle.kernel, bundle.initBlock, bundle.baseBlock, writableDisk,
        readOnly, writable, bootLog,
      ]
      let files = [
        open(bundle.kernel.path, O_RDONLY | O_CLOEXEC),
        open(bundle.initBlock.path, O_RDONLY | O_CLOEXEC),
        open(bundle.baseBlock.path, O_RDONLY | O_CLOEXEC),
        open(writableDisk.path, O_RDWR | O_CLOEXEC),
        open(readOnly.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC),
        open(writable.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC),
        open(bootLog.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600),
      ]
      guard files.allSatisfy({ $0 >= 0 }) else { throw F09Error.system("open worker resource", errno) }
      defer { for descriptor in files { close(descriptor) } }
      guard zip(files, resourcePaths).allSatisfy({ pair in
        sameIdentity(descriptor: pair.0, path: pair.1.path)
      })
      else { throw F09Error.assertion("resource path identity changed after preflight") }
      let profileURL = directory.appendingPathComponent("worker.sb")
      let profile = try F09SeatbeltProfile.make(
        workerExecutable: workerExecutable, kernel: bundle.kernel,
        initialFilesystem: bundle.initBlock, baseFilesystem: bundle.baseBlock,
        writableDisk: writableDisk, bootLog: bootLog, readOnlyShare: readOnly,
        writableShare: writable, temporaryDirectory: temporary)
      try profile.write(to: profileURL)
      let profileSHA256 = try F02Hash.sha256(profileURL)
      let outputURL = directory.appendingPathComponent("worker-report.json")
      let errorURL = directory.appendingPathComponent("worker.stderr.log")
      let output = open(outputURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      let error = open(errorURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard output >= 0, error >= 0 else { throw F09Error.system("worker evidence", errno) }
      defer { close(output); close(error) }
      var arguments = [
        "worker", "--loopback-port", String(fixtures.tcpPort),
        "--keychain", keychainPath, "--keychain-service", service,
        "--keychain-account", account, "--kernel", bundle.kernel.path,
        "--init", bundle.initBlock.path, "--base", bundle.baseBlock.path,
        "--writable", writableDisk.path, "--boot-log", bootLog.path,
        "--share-ro", readOnly.path,
        "--share-rw", writable.path,
      ]
      for path in forbidden { arguments += ["--forbidden", path] }
      let result = try F09Spawner.run(
        executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
        arguments: ["-f", profileURL.path, workerExecutable.path] + arguments,
        descriptors: [
          (session.vmDescriptor, 8), (session.workerControlDescriptor, 12),
        ], stdout: output, stderr: error,
        environment: [
          "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
          "TMPDIR": temporary.path,
        ],
        afterSpawn: { _ in session.closeParentControl() })
      let helperStatus = session.wait()
      guard exitedNormally(result.status), exitCode(result.status) == 0 else {
        let detail = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
        throw F09Error.assertion("sandboxed worker exited abnormally: \(detail)")
      }
      let report = try F09JSON.decoder.decode(
        F09WorkerReport.self, from: Data(contentsOf: outputURL))
      return (report, session.packetIdentity, exitedNormally(helperStatus), profileSHA256)
    }

    private static func exitedNormally(_ status: Int32) -> Bool {
      status & 0x7f == 0
    }

    private static func exitCode(_ status: Int32) -> Int32 {
      (status >> 8) & 0xff
    }

    private static func sameIdentity(descriptor: Int32, path: String) -> Bool {
      var descriptorStatus = stat()
      var pathStatus = stat()
      return fstat(descriptor, &descriptorStatus) == 0
        && stat(path, &pathStatus) == 0
        && descriptorStatus.st_dev == pathStatus.st_dev
        && descriptorStatus.st_ino == pathStatus.st_ino
    }
  }
#endif
