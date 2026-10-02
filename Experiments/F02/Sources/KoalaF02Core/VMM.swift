#if os(macOS)
  import Containerization
  import ContainerizationExtras
  import Foundation
  import NIOCore
  @preconcurrency import Virtualization

  public struct F02BalloonExtension: VZInstanceExtension {
    public init() {}

    public func configureVZ(
      _ config: inout VZVirtualMachineConfiguration,
      allocator: any AddressAllocator<Character>,
      storageDeviceCount: Int,
      mountsByID: [String: [Containerization.Mount]]
    ) throws {
      config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }
  }

  public struct F02VMM: VirtualMachineManager {
    private let base: VZVirtualMachineManager

    public init(
      kernel: Kernel,
      initialFilesystem: Containerization.Mount,
      group: (any EventLoopGroup)? = nil
    ) {
      self.base = VZVirtualMachineManager(
        kernel: kernel,
        initialFilesystem: initialFilesystem,
        group: group
      )
    }

    public func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
      let augmented = Self.augment(config.configuration)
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
      augmented.extensions.append(F02BalloonExtension())
      return augmented
    }
  }
#endif
