#if os(macOS)
  import Darwin
  import Dispatch
  import Foundation

  public final class F06EchoFixtures: @unchecked Sendable {
    public let tcpPort: UInt16
    public let udpPort: UInt16
    private let tcpSocket: Int32
    private let udpSocket: Int32
    private let queue = DispatchQueue(label: "koala.f06.echo", attributes: .concurrent)
    private var stopped = false
    private let lock = NSLock()

    public init() throws {
      tcpSocket = socket(AF_INET, SOCK_STREAM, 0)
      udpSocket = socket(AF_INET, SOCK_DGRAM, 0)
      guard tcpSocket >= 0, udpSocket >= 0 else { throw F06HelperError.system("fixture socket", errno) }
      try Self.markCloseOnExec(tcpSocket)
      try Self.markCloseOnExec(udpSocket)
      var one: Int32 = 1
      _ = setsockopt(tcpSocket, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout.size(ofValue: one)))
      _ = setsockopt(tcpSocket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
      tcpPort = try Self.bindLoopback(tcpSocket)
      udpPort = try Self.bindLoopback(udpSocket)
      guard listen(tcpSocket, 16) == 0 else { throw F06HelperError.system("listen", errno) }
      start()
    }

    private static func bindLoopback(_ descriptor: Int32) throws -> UInt16 {
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = 0
      address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard result == 0 else { throw F06HelperError.system("bind", errno) }
      var actual = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      guard withUnsafeMutablePointer(to: &actual, {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
      }) == 0 else { throw F06HelperError.system("getsockname", errno) }
      return UInt16(bigEndian: actual.sin_port)
    }

    private static func markCloseOnExec(_ descriptor: Int32) throws {
      let flags = fcntl(descriptor, F_GETFD)
      guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
        throw F06HelperError.system("fcntl(FD_CLOEXEC)", errno)
      }
    }

    private func start() {
      queue.async { [self] in
        while !isStopped {
          let client = accept(tcpSocket, nil, nil)
          if client < 0 { if isStopped { return }; continue }
          queue.async { Self.echoTCP(client) }
        }
      }
      queue.async { [self] in
        var buffer = [UInt8](repeating: 0, count: 65_507)
        while !isStopped {
          var peer = sockaddr_storage()
          var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
          let count = withUnsafeMutablePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
              recvfrom(udpSocket, &buffer, buffer.count, 0, address, &length)
            }
          }
          if count <= 0 { if isStopped { return }; continue }
          _ = withUnsafePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
              sendto(udpSocket, buffer, count, 0, address, length)
            }
          }
        }
      }
    }

    private static func echoTCP(_ descriptor: Int32) {
      defer { close(descriptor) }
      var one: Int32 = 1
      _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
      var buffer = [UInt8](repeating: 0, count: 16_384)
      while true {
        let count = recv(descriptor, &buffer, buffer.count, 0)
        if count <= 0 { return }
        var offset = 0
        while offset < count {
          let written = buffer.withUnsafeBytes { bytes in
            send(descriptor, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
          }
          if written <= 0 { return }
          offset += written
        }
      }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    public func stop() {
      let shouldClose = lock.withLock { () -> Bool in
        if stopped { return false }
        stopped = true
        return true
      }
      if shouldClose { shutdown(tcpSocket, SHUT_RDWR); shutdown(udpSocket, SHUT_RDWR); close(tcpSocket); close(udpSocket) }
    }

    deinit { stop() }
  }

  public enum F06HostNetwork {
    public static func snapshot() throws -> String {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
      process.arguments = ["-rn", "-f", "inet"]
      let output = Pipe()
      process.standardOutput = output
      process.standardError = output
      try process.run()
      process.waitUntilExit()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      return String(decoding: data, as: UTF8.self)
    }

    public static func connectedIPv4Prefixes() throws -> [String] {
      var head: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&head) == 0 else { throw F06HelperError.system("getifaddrs", errno) }
      defer { freeifaddrs(head) }
      var prefixes = Set<String>()
      var cursor = head
      while let pointer = cursor {
        let entry = pointer.pointee
        cursor = entry.ifa_next
        guard let address = entry.ifa_addr, let mask = entry.ifa_netmask,
          address.pointee.sa_family == UInt8(AF_INET),
          mask.pointee.sa_family == UInt8(AF_INET)
        else { continue }
        let address4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          $0.pointee.sin_addr.s_addr
        }
        let mask4 = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          $0.pointee.sin_addr.s_addr
        }
        let hostAddress = UInt32(bigEndian: address4)
        let hostMask = UInt32(bigEndian: mask4)
        let network = hostAddress & hostMask
        let prefixLength = hostMask.nonzeroBitCount
        prefixes.insert(
          "\((network >> 24) & 255).\((network >> 16) & 255).\((network >> 8) & 255).\(network & 255)/\(prefixLength)"
        )
      }
      return prefixes.sorted()
    }
  }
#endif
