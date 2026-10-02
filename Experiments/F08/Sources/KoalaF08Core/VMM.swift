#if os(macOS)
  import Containerization
  import ContainerizationExtras
  import Foundation
  import NIOCore
  @preconcurrency import Virtualization

  public struct F08BootExtension: VZInstanceExtension {
    public init() {}

    public func configureVZ(
      _ config: inout VZVirtualMachineConfiguration,
      allocator: any AddressAllocator<Character>,
      storageDeviceCount: Int,
      mountsByID: [String: [Containerization.Mount]]
    ) throws {
      guard let loader = config.bootLoader as? VZLinuxBootLoader else {
        throw F08Error.assertion("expected a configured Linux boot loader")
      }
      let original = loader.commandLine
      var tokens = original.split(separator: " ").map(String.init)
      tokens.removeAll { $0 == "ro" || $0.hasPrefix("init=") }
      tokens.append(contentsOf: [
        "rw", "init=/sbin/init", "systemd.unified_cgroup_hierarchy=1",
        "systemd.legacy_systemd_cgroup_controller=0",
      ])
      loader.commandLine = tokens.joined(separator: " ")
      config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }
  }

  public struct F08VMM: VirtualMachineManager {
    private let base: VZVirtualMachineManager

    public init(
      kernel: Kernel,
      initialFilesystem: Containerization.Mount,
      group: (any EventLoopGroup)? = nil
    ) {
      self.base = VZVirtualMachineManager(
        kernel: kernel, initialFilesystem: initialFilesystem, group: group)
    }

    public func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
      var augmented = Self.augment(config.configuration)
      augmented.extensions.append(F08BootExtension())
      return try base.create(config: StandardVMConfig(configuration: augmented))
    }

    static func augment(_ configuration: VMConfiguration) -> VMConfiguration {
      var augmented = configuration
      for key in augmented.mountsByID.keys {
        guard !augmented.mountsByID[key]!.isEmpty else { continue }
        if !augmented.mountsByID[key]![0].options.contains("ro") {
          augmented.mountsByID[key]![0].options.append("ro")
        }
      }
      return augmented
    }
  }
#endif
