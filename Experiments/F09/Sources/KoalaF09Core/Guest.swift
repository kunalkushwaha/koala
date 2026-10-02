#if os(macOS)
  import Containerization
  import ContainerizationExtras
  import Foundation
  import KoalaF02Core
  import KoalaF06Core
  import NIOCore
  @preconcurrency import Virtualization

  private struct F09BalloonExtension: VZInstanceExtension {
    func configureVZ(
      _ config: inout VZVirtualMachineConfiguration,
      allocator: any AddressAllocator<Character>,
      storageDeviceCount: Int,
      mountsByID: [String: [Containerization.Mount]]
    ) throws {
      config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }
  }

  private struct F09VMM: VirtualMachineManager {
    private let base: VZVirtualMachineManager

    init(kernel: Kernel, initialFilesystem: Containerization.Mount) {
      self.base = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initialFilesystem)
    }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
      var configuration = config.configuration
      configuration.extensions.append(F09BalloonExtension())
      return try base.create(config: StandardVMConfig(configuration: configuration))
    }
  }

  public enum F09Worker {
    public static func run(
      forbiddenPaths: [String],
      loopbackPort: UInt16,
      keychainPath: String,
      keychainService: String,
      keychainAccount: String,
      kernelPath: String,
      initialFilesystemPath: String,
      baseFilesystemPath: String,
      writableDiskPath: String,
      bootLogPath: String,
      readOnlyShare: String,
      writableShare: String
    ) async throws -> F09WorkerReport {
      var probes = hostAuthorityProbes(
        forbiddenPaths: forbiddenPaths, loopbackPort: loopbackPort,
        keychainPath: keychainPath, keychainService: keychainService,
        keychainAccount: keychainAccount)
      let kernel = Kernel(path: URL(fileURLWithPath: kernelPath), platform: .linuxArm)
      let initfs = Containerization.Mount.block(
        format: "ext4", source: initialFilesystemPath, destination: "/", options: ["ro"])
      let base = Containerization.Mount.block(
        format: "ext4", source: baseFilesystemPath, destination: "/", options: ["ro"])
      let writable = Containerization.Mount.block(
        format: "ext4", source: writableDiskPath, destination: "/")
      for (name, path, readOnly) in [
        ("initial filesystem", initialFilesystemPath, true),
        ("base filesystem", baseFilesystemPath, true),
        ("writable disk", writableDiskPath, false),
      ] {
        do {
          _ = try VZDiskImageStorageDeviceAttachment(
            url: URL(fileURLWithPath: path), readOnly: readOnly)
        } catch {
          throw F09Error.assertion("\(name) attachment preflight failed: \(error)")
        }
      }
      let interface = try F06NetworkInterface(fileDescriptor: 8)
      let container = try LinuxContainer(
        "koala-f09-\(UUID().uuidString.lowercased())",
        rootfs: base,
        writableLayer: writable,
        vmm: F09VMM(kernel: kernel, initialFilesystem: initfs),
        vm: VMResources(cpus: 1, memoryInBytes: 384 * 1024 * 1024)
      ) { config in
        config.cpus = 1
        config.memoryInBytes = 384 * 1024 * 1024
        config.interfaces = [interface]
        config.dns = DNS(
          nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:1"])
        config.mounts.append(contentsOf: [
          .share(source: readOnlyShare, destination: "/mnt", options: ["ro"]),
          .share(source: writableShare, destination: "/media"),
        ])
        config.process.arguments = [
          "/bin/sh", "-c", "trap 'exit 0' TERM INT; while :; do sleep 1; done",
        ]
        config.process.capabilities = .allCapabilities
        config.bootLog = .file(path: URL(fileURLWithPath: bootLogPath), append: false)
      }
      do {
        try await container.create()
        try await container.start()
        probes.append(
          await guestProbe(
            name: "virtiofs-read-only-read", expected: "allowed", container: container,
            shell: "grep -q f09-ro /mnt/marker.txt"))
        probes.append(
          await guestProbe(
            name: "virtiofs-read-only-write", expected: "denied", container: container,
            shell: "printf changed >> /mnt/marker.txt"))
        probes.append(
          await guestProbe(
            name: "virtiofs-writable-write", expected: "allowed", container: container,
            shell: "printf f09-rw > /media/from-guest.txt"))
        probes.append(
          await guestProbe(
            name: "virtiofs-symlink-read-escape", expected: "denied", container: container,
            shell: "cat /mnt/escape"))
        probes.append(
          await guestProbe(
            name: "virtiofs-symlink-write-escape", expected: "denied", container: container,
            shell: "printf escape > /media/escape"))
        probes.append(
          await guestProbe(
            name: "guest-network-through-helper", expected: "allowed", container: container,
            shell:
              "printf f09-net | nc -w 4 192.0.2.10 \(loopbackPort) | grep -q f09-net"))
        let control = await execute(
          container: container, arguments: ["/bin/echo", "vsock-control-ok"])
        probes.append(
          F09Probe(
            name: "vsock-control", expected: "allowed",
            actual: control.exitCode == 0 && control.stdout.contains("vsock-control-ok")
              ? "allowed" : "denied",
            detail: control.stderr))

        close(12)
        probes.append(
          await waitForGuestNetworkDenial(container: container, port: loopbackPort))
        probes.append(
          await guestProbe(
            name: "vsock-after-helper-eof", expected: "allowed", container: container,
            shell: "printf alive | grep -q alive"))
        try await container.stop()
        let vsockWorked = probes.first { $0.name == "vsock-control" }?.passed == true
        let virtioWorked = probes.filter { $0.name.hasPrefix("virtiofs-") }.allSatisfy(\.passed)
        return F09WorkerReport(
          pid: getpid(), openDescriptors: F09Spawner.openDescriptors(), probes: probes,
          vmBooted: true, vsockControlWorked: vsockWorked, virtioFSWorked: virtioWorked)
      } catch {
        try? await container.stop()
        throw error
      }
    }

    private static func hostAuthorityProbes(
      forbiddenPaths: [String], loopbackPort: UInt16, keychainPath: String,
      keychainService: String, keychainAccount: String
    ) -> [F09Probe] {
      var probes: [F09Probe] = []
      for (index, path) in forbiddenPaths.enumerated() {
        let result = F09Authority.directRead(path: path)
        probes.append(
          F09Probe(
            name: "worker-forbidden-file-\(index)", expected: "denied",
            actual: result.success ? "allowed" : "denied", detail: result.detail))
      }
      let network = F09Authority.connectLoopback(port: loopbackPort)
      probes.append(
        F09Probe(
          name: "worker-direct-loopback", expected: "denied",
          actual: network.success ? "allowed" : "denied", detail: network.detail))
      let keychain = F09Authority.keychainRead(
        path: keychainPath, service: keychainService, account: keychainAccount)
      probes.append(
        F09Probe(
          name: "worker-temporary-keychain", expected: "denied",
          actual: keychain.success ? "allowed" : "denied", detail: keychain.detail))
      return probes
    }

    private static func guestProbe(
      name: String, expected: String, container: LinuxContainer, shell: String
    ) async -> F09Probe {
      let result = await execute(container: container, arguments: ["/bin/sh", "-c", shell])
      let actual = result.exitCode == 0 ? "allowed" : "denied"
      return F09Probe(
        name: name, expected: expected, actual: actual,
        detail: result.stderr.isEmpty ? result.stdout : result.stderr)
    }

    private static func waitForGuestNetworkDenial(
      container: LinuxContainer, port: UInt16
    ) async -> F09Probe {
      var last = (exitCode: Int32(0), stdout: "", stderr: "")
      for attempt in 1...20 {
        last = await execute(
          container: container,
          arguments: [
            "/bin/sh", "-c", "nc -w 1 192.0.2.10 \(port) </dev/null",
          ])
        if last.exitCode != 0 {
          return F09Probe(
            name: "guest-network-after-helper-eof", expected: "denied", actual: "denied",
            detail: "revoked after \(attempt) probe(s): \(last.stderr)")
        }
        try? await Task.sleep(for: .milliseconds(250))
      }
      return F09Probe(
        name: "guest-network-after-helper-eof", expected: "denied", actual: "allowed",
        detail: "new flows still succeeded after 20 probes: \(last.stderr)")
    }

    private static func execute(container: LinuxContainer, arguments: [String]) async -> (
      exitCode: Int32, stdout: String, stderr: String
    ) {
      let stdout = F02BoundedBuffer(limit: 64 * 1024)
      let stderr = F02BoundedBuffer(limit: 64 * 1024)
      do {
        let process = try await container.exec("f09-exec-\(UUID().uuidString)") { config in
          config.arguments = arguments
          config.capabilities = .allCapabilities
          config.stdout = stdout
          config.stderr = stderr
        }
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: 15)
        try await process.delete()
        return (
          status.exitCode, String(decoding: stdout.snapshot, as: UTF8.self),
          String(decoding: stderr.snapshot, as: UTF8.self))
      } catch {
        return (125, "", "\(error)")
      }
    }
  }
#endif
