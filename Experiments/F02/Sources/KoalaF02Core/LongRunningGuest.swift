#if os(macOS)
  import Containerization
  import Foundation
  @preconcurrency import Virtualization

  public struct F02GuestExecResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
  }

  public struct F02GuestMemory: Sendable {
    public let usageBytes: UInt64
    public let cacheBytes: UInt64
    public let anonBytes: UInt64
    public let limitBytes: UInt64
  }

  /// A narrow feasibility wrapper for tasks that need to hold one lean guest
  /// across host-process lifecycle experiments.
  public final class F02LongRunningGuest: @unchecked Sendable {
    private let container: LinuxContainer
    private let grantAllGuestCapabilities: Bool

    private init(container: LinuxContainer, grantAllGuestCapabilities: Bool) {
      self.container = container
      self.grantAllGuestCapabilities = grantAllGuestCapabilities
    }

    public static func start(
      id: String,
      bundle: F02ArtifactBundle,
      writableBlock: URL,
      bootLog: URL,
      memoryInBytes: UInt64 = 256 * 1024 * 1024,
      interfaces: [any Interface] = [],
      dns: DNS? = nil,
      grantAllGuestCapabilities: Bool = false
    ) async throws -> F02LongRunningGuest {
      try bundle.validateFiles()
      let kernel = Kernel(path: bundle.kernel, platform: .linuxArm)
      let initfs = Containerization.Mount.block(
        format: "ext4",
        source: bundle.initBlock.path,
        destination: "/",
        options: ["ro"]
      )
      let base = Containerization.Mount.block(
        format: "ext4",
        source: bundle.baseBlock.path,
        destination: "/",
        options: ["ro"]
      )
      let writable = Containerization.Mount.block(
        format: "ext4",
        source: writableBlock.path,
        destination: "/"
      )
      let container = try LinuxContainer(
        id,
        rootfs: base,
        writableLayer: writable,
        vmm: F02VMM(kernel: kernel, initialFilesystem: initfs),
        vm: VMResources(cpus: 1, memoryInBytes: memoryInBytes)
      ) { config in
        config.cpus = 1
        config.memoryInBytes = memoryInBytes
        config.interfaces = interfaces
        config.dns = dns
        config.process.arguments = [
          "/bin/sh", "-c", "trap 'exit 0' TERM INT; while :; do sleep 1; done",
        ]
        if grantAllGuestCapabilities {
          config.process.capabilities = .allCapabilities
        }
        config.bootLog = .file(path: bootLog, append: false)
      }
      do {
        try await container.create()
        try await container.start()
        return F02LongRunningGuest(
          container: container,
          grantAllGuestCapabilities: grantAllGuestCapabilities
        )
      } catch {
        try? await container.stop()
        throw error
      }
    }

    public func stop() async throws {
      try await container.stop()
    }

    public func execute(_ arguments: [String], timeoutInSeconds: Int64 = 30) async throws
      -> F02GuestExecResult
    {
      let stdout = F02BoundedBuffer(limit: 64 * 1024)
      let stderr = F02BoundedBuffer(limit: 64 * 1024)
      let process = try await container.exec("f02-exec-\(UUID().uuidString)") { config in
        config.arguments = arguments
        if self.grantAllGuestCapabilities {
          config.capabilities = .allCapabilities
        }
        config.stdout = stdout
        config.stderr = stderr
      }
      do {
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: timeoutInSeconds)
        try await process.delete()
        return F02GuestExecResult(
          exitCode: status.exitCode,
          stdout: String(decoding: stdout.snapshot, as: UTF8.self),
          stderr: String(decoding: stderr.snapshot, as: UTF8.self)
        )
      } catch {
        try? await process.delete()
        throw error
      }
    }

    public func guestMemory() async throws -> F02GuestMemory {
      guard let memory = try await container.statistics().memory else {
        throw F02Error.assertion("guest did not return memory statistics")
      }
      return F02GuestMemory(
        usageBytes: memory.usageBytes,
        cacheBytes: memory.cacheBytes,
        anonBytes: memory.anon,
        limitBytes: memory.limitBytes
      )
    }

    public func setBalloonTarget(_ bytes: UInt64) async throws -> UInt64 {
      try await container.withVirtualMachineInstance { instance in
        guard let instance = instance as? VZVirtualMachineInstance else {
          throw F02Error.assertion("runtime did not create a VZ virtual machine instance")
        }
        return try instance.vmQueue.sync {
          guard instance.vzVirtualMachine.memoryBalloonDevices.count == 1,
            let balloon = instance.vzVirtualMachine.memoryBalloonDevices.first
              as? VZVirtioTraditionalMemoryBalloonDevice
          else {
            throw F02Error.assertion("expected exactly one traditional memory balloon")
          }
          balloon.targetVirtualMachineMemorySize = bytes
          return balloon.targetVirtualMachineMemorySize
        }
      }
    }

    public func memoryDeviceInventory() async throws -> (
      traditionalBalloonCount: Int, freePageReporting: Bool
    ) {
      try await container.withVirtualMachineInstance { instance in
        guard let instance = instance as? VZVirtualMachineInstance else {
          throw F02Error.assertion("runtime did not create a VZ virtual machine instance")
        }
        return instance.vmQueue.sync {
          let balloons = instance.vzVirtualMachine.memoryBalloonDevices.compactMap {
            $0 as? VZVirtioTraditionalMemoryBalloonDevice
          }
          // Virtualization.framework exposes the traditional balloon here but
          // no separately configurable free-page-reporting device/capability.
          return (balloons.count, false)
        }
      }
    }

    public func pause() async throws {
      try await container.withVirtualMachineInstance { instance in
        try await instance.pause()
      }
    }

    public func resume() async throws {
      try await container.withVirtualMachineInstance { instance in
        try await instance.resume()
      }
    }
  }
#endif
