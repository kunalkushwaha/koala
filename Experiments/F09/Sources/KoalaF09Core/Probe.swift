import Darwin
import Foundation
import Security

public enum F09Authority {
  public static func read(descriptor: Int32, maximum: Int = 1 << 20) throws -> Data {
    guard lseek(descriptor, 0, SEEK_SET) >= 0 else {
      throw F09Error.system("lseek", errno)
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count <= maximum {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count == 0 { return data }
      if count < 0 {
        if errno == EINTR { continue }
        throw F09Error.system("read", errno)
      }
      data.append(contentsOf: buffer[0..<count])
    }
    throw F09Error.invalid("input exceeds \(maximum) bytes")
  }

  public static func directRead(path: String) -> (success: Bool, detail: String) {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return (false, String(cString: strerror(errno))) }
    close(descriptor)
    return (true, "opened")
  }

  public static func connectLoopback(port: UInt16) -> (success: Bool, detail: String) {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return (false, String(cString: strerror(errno))) }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    return result == 0
      ? (true, "connected") : (false, String(cString: strerror(errno)))
  }

  public static func keychainRead(path: String, service: String, account: String) -> (
    success: Bool, detail: String
  ) {
    var keychain: SecKeychain?
    let openStatus = SecKeychainOpen(path, &keychain)
    guard openStatus == errSecSuccess, let keychain else {
      return (false, "SecKeychainOpen=\(openStatus)")
    }
    var length: UInt32 = 0
    var bytes: UnsafeMutableRawPointer?
    let status = service.withCString { servicePointer in
      account.withCString { accountPointer in
        SecKeychainFindGenericPassword(
          keychain, UInt32(service.utf8.count), servicePointer,
          UInt32(account.utf8.count), accountPointer, &length, &bytes, nil)
      }
    }
    if let bytes { SecKeychainItemFreeContent(nil, bytes) }
    return status == errSecSuccess
      ? (true, "read \(length) bytes") : (false, "SecKeychainFindGenericPassword=\(status)")
  }

  public static func makeRoleReport(
    role: String,
    allowedDescriptor: Int32?,
    allowedMarker: String?,
    forbiddenPaths: [String],
    loopbackPort: UInt16,
    networkExpected: Bool,
    keychainPath: String,
    keychainService: String,
    keychainAccount: String
  ) -> F09RoleReport {
    var probes: [F09Probe] = []
    if let allowedDescriptor, let allowedMarker {
      let value = (try? String(decoding: read(descriptor: allowedDescriptor), as: UTF8.self)) ?? ""
      probes.append(
        F09Probe(
          name: "inherited-authorized-input", expected: "allowed",
          actual: value.contains(allowedMarker) ? "allowed" : "denied", detail: value))
    }
    for (index, path) in forbiddenPaths.enumerated() {
      let result = directRead(path: path)
      probes.append(
        F09Probe(
          name: "forbidden-file-\(index)", expected: "denied",
          actual: result.success ? "allowed" : "denied", detail: result.detail))
    }
    let network = connectLoopback(port: loopbackPort)
    probes.append(
      F09Probe(
        name: "direct-loopback", expected: networkExpected ? "allowed" : "denied",
        actual: network.success ? "allowed" : "denied", detail: network.detail))
    let keychain = keychainRead(
      path: keychainPath, service: keychainService, account: keychainAccount)
    probes.append(
      F09Probe(
        name: "temporary-keychain", expected: "denied",
        actual: keychain.success ? "allowed" : "denied", detail: keychain.detail))
    return F09RoleReport(
      role: role, pid: getpid(), openDescriptors: F09Spawner.openDescriptors(), probes: probes)
  }
}
