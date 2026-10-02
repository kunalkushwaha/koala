#if os(macOS)
  import Containerization
  import ContainerizationExtras
  import Foundation
  @preconcurrency import Virtualization

  public final class F06NetworkInterface: Interface, VZInterface, @unchecked Sendable {
    public let ipv4Address: CIDRv4
    public let ipv4Gateway: IPv4Address?
    public let ipv6Address: CIDRv6? = nil
    public let ipv6Gateway: IPv6Address? = nil
    public let macAddress: MACAddress?
    public let mtu: UInt32 = 1500
    private let fileHandle: FileHandle

    public init(fileDescriptor: Int32) throws {
      self.ipv4Address = try CIDRv4("192.168.127.2/24")
      self.ipv4Gateway = try IPv4Address("192.168.127.1")
      self.macAddress = try MACAddress("5a:94:ef:e4:0c:ee")
      self.fileHandle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: false)
    }

    public func device() throws -> VZVirtioNetworkDeviceConfiguration {
      let device = VZVirtioNetworkDeviceConfiguration()
      device.macAddress = VZMACAddress(string: "5a:94:ef:e4:0c:ee")!
      let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
      attachment.maximumTransmissionUnit = Int(mtu)
      device.attachment = attachment
      return device
    }
  }
#endif
