#if os(macOS)
  import Containerization
  import Foundation
  import KoalaF02Core
  import KoalaF06Core

  public struct F08GuestExecResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
  }

  public final class F08Guest: @unchecked Sendable {
    private let container: LinuxContainer

    private init(container: LinuxContainer) {
      self.container = container
    }

    public static func start(
      id: String,
      f02: F02ArtifactBundle,
      full: F08ArtifactBundle,
      rootDisk: URL,
      controlWritable: URL,
      bootLog: URL,
      memoryMiB: Int,
      interface: F06NetworkInterface
    ) async throws -> F08Guest {
      let kernel = Kernel(path: full.kernel, platform: .linuxArm)
      let fullRoot = Containerization.Mount.block(
        format: "ext4", source: rootDisk.path, destination: "/")
      let controlRoot = Containerization.Mount.block(
        format: "ext4", source: f02.baseBlock.path, destination: "/", options: ["ro"])
      let controlWritableMount = Containerization.Mount.block(
        format: "ext4", source: controlWritable.path, destination: "/")
      let bytes = UInt64(memoryMiB) * 1024 * 1024
      let container = try LinuxContainer(
        id,
        rootfs: controlRoot,
        writableLayer: controlWritableMount,
        vmm: F08VMM(kernel: kernel, initialFilesystem: fullRoot),
        vm: VMResources(cpus: 2, memoryInBytes: bytes)
      ) { config in
        config.cpus = 2
        config.memoryInBytes = bytes
        config.interfaces = [interface]
        config.dns = DNS(
          nameservers: ["192.168.127.1"], options: ["timeout:1", "attempts:2"])
        config.process.arguments = [
          "/bin/sh", "-c", "trap 'exit 0' TERM INT; while :; do sleep 1; done",
        ]
        config.process.capabilities = .allCapabilities
        config.mounts.append(
          .any(
            type: "none", source: "/mnt/koala-host/root", destination: "/host",
            options: ["rbind", "rw"]
          ))
        config.maskedPaths = []
        config.readonlyPaths = []
        config.bootLog = .file(path: bootLog, append: false)
      }
      do {
        try await container.create()
        try await container.start()
        return F08Guest(container: container)
      } catch {
        try? await container.stop()
        throw error
      }
    }

    public func executeControl(
      _ arguments: [String], timeoutInSeconds: Int64 = 60,
      allowAgentLossAfterExit: Bool = false
    ) async throws -> F08GuestExecResult {
      let stdout = F02BoundedBuffer(limit: 2 * 1024 * 1024)
      let stderr = F02BoundedBuffer(limit: 2 * 1024 * 1024)
      let process = try await container.exec("f08-exec-\(UUID().uuidString)") { config in
        config.arguments = arguments
        config.capabilities = .allCapabilities
        config.stdout = stdout
        config.stderr = stderr
      }
      do {
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: timeoutInSeconds)
        if allowAgentLossAfterExit {
          try? await process.delete()
        } else {
          try await process.delete()
        }
        return F08GuestExecResult(
          exitCode: status.exitCode,
          stdout: String(decoding: stdout.snapshot, as: UTF8.self),
          stderr: String(decoding: stderr.snapshot, as: UTF8.self)
        )
      } catch {
        try? await process.delete()
        throw error
      }
    }

    public func executeHost(
      _ shell: String, timeoutInSeconds: Int64 = 60,
      allowAgentLossAfterExit: Bool = false
    ) async throws -> F08GuestExecResult {
      try await executeControl(
        Self.hostCommandArguments(shell),
        timeoutInSeconds: timeoutInSeconds,
        allowAgentLossAfterExit: allowAgentLossAfterExit
      )
    }

    static func hostCommandArguments(_ shell: String) -> [String] {
      // The wrapper recursively preserves the full system root, including its
      // /run, /proc, /sys and /dev mounts. Enter it with Alpine's static
      // BusyBox so the bridge has no dependency on the full root's loader.
      [
        "/bin/busybox", "chroot", "/host",
        "/usr/local/sbin/koala-host-exec", "client", shell,
      ]
    }

    public func forcedStop() async {
      // Let Containerization clean up its guest processes while the agent is
      // still reachable; stopping VZ first makes its cleanup RPCs wait forever.
      try? await container.stop()
    }

    public func cleanPoweroff(timeout: Duration = .seconds(30)) async throws -> Bool {
      var requestFailure: String?
      do {
        let request = try await executeHost(
          "systemctl poweroff", timeoutInSeconds: 10, allowAgentLossAfterExit: true)
        if request.exitCode != 0 {
          requestFailure = "exit \(request.exitCode): \(request.stderr)"
        }
      } catch {
        // A successful poweroff tears down vminitd and can close the exec stream
        // before its final status arrives. The VZ state below is authoritative.
        requestFailure = "agent stream ended: \(error)"
      }
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: timeout)
      while clock.now < deadline {
        let stopped = try await container.withVirtualMachineInstance { instance in
          instance.state == .stopped
        }
        if stopped {
          return true
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      if let requestFailure {
        throw F08Error.assertion("systemctl poweroff did not stop VZ (\(requestFailure))")
      }
      return false
    }
  }
#endif
