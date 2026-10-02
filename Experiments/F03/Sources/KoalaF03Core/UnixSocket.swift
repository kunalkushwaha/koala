import Darwin
import Foundation

public enum F03UnixSocket {
  public static func request(path: String, payload: Data) throws -> Data {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw posix("socket")
    }
    defer { Darwin.close(descriptor) }
    try withAddress(path: path) { address, length in
      guard Darwin.connect(descriptor, address, length) == 0 else {
        throw posix("connect \(path)")
      }
    }
    try writeAll(descriptor: descriptor, data: payload)
    _ = Darwin.shutdown(descriptor, SHUT_WR)
    return try readAll(descriptor: descriptor, limit: 16 * 1024)
  }

  public static func serve(
    path: String,
    handler: (Data) throws -> (response: Data, stop: Bool)
  ) throws {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw posix("socket")
    }
    defer {
      Darwin.close(descriptor)
      unlink(path)
    }
    unlink(path)
    try withAddress(path: path) { address, length in
      guard Darwin.bind(descriptor, address, length) == 0 else {
        throw posix("bind \(path)")
      }
    }
    guard chmod(path, 0o600) == 0 else {
      throw posix("chmod \(path)")
    }
    guard Darwin.listen(descriptor, 8) == 0 else {
      throw posix("listen")
    }

    while true {
      let client = Darwin.accept(descriptor, nil, nil)
      if client < 0 {
        if errno == EINTR { continue }
        throw posix("accept")
      }
      do {
        let request = try readAll(descriptor: client, limit: 16 * 1024)
        let result = try handler(request)
        try writeAll(descriptor: client, data: result.response)
        Darwin.close(client)
        if result.stop { return }
      } catch {
        Darwin.close(client)
      }
    }
  }

  private static func withAddress<T>(
    path: String,
    _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
  ) throws -> T {
    let bytes = Array(path.utf8)
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard bytes.count + 1 <= capacity else {
      throw F03Error.invalid("Unix socket path is too long: \(path)")
    }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      raw.copyBytes(from: bytes)
    }
    let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
    return try withUnsafePointer(to: &address) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        try body($0, length)
      }
    }
  }

  private static func writeAll(descriptor: Int32, data: Data) throws {
    try data.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let count = Darwin.write(
          descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
        if count < 0 {
          if errno == EINTR { continue }
          throw posix("write")
        }
        offset += count
      }
    }
  }

  private static func readAll(descriptor: Int32, limit: Int) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count == 0 { return result }
      if count < 0 {
        if errno == EINTR { continue }
        throw posix("read")
      }
      guard result.count + count <= limit else {
        throw F03Error.invalid("control message exceeds \(limit) bytes")
      }
      result.append(contentsOf: buffer[0..<count])
    }
  }

  private static func posix(_ operation: String) -> F03Error {
    F03Error.io("\(operation) failed: \(String(cString: strerror(errno)))")
  }
}
