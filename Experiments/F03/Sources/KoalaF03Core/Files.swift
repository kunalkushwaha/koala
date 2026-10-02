import Darwin
import Foundation

public enum F03Files {
  public static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  public static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  public static func prepareRunDirectory(_ root: URL) throws {
    try FileManager.default.createDirectory(
      at: root,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    guard chmod(root.path, 0o700) == 0 else {
      throw F03Error.io("chmod run directory failed: \(String(cString: strerror(errno)))")
    }
  }

  public static func writeJSON<T: Encodable>(_ value: T, to url: URL, mode: mode_t = 0o600)
    throws
  {
    var data = try encoder.encode(value)
    data.append(0x0a)
    let temporary = url.deletingLastPathComponent().appendingPathComponent(
      ".\(url.lastPathComponent).tmp")
    try data.write(to: temporary, options: .atomic)
    guard chmod(temporary.path, mode) == 0 else {
      throw F03Error.io("chmod \(temporary.path) failed: \(String(cString: strerror(errno)))")
    }
    if FileManager.default.fileExists(atPath: url.path) {
      _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
    } else {
      try FileManager.default.moveItem(at: temporary, to: url)
    }
  }

  public static func writeNewJSON<T: Encodable>(_ value: T, to url: URL, mode: mode_t = 0o600)
    throws
  {
    var data = try encoder.encode(value)
    data.append(0x0a)
    guard FileManager.default.createFile(atPath: url.path, contents: data) else {
      throw F03Error.io("create \(url.path) failed")
    }
    guard chmod(url.path, mode) == 0 else {
      throw F03Error.io("chmod \(url.path) failed: \(String(cString: strerror(errno)))")
    }
  }

  public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    try decoder.decode(type, from: Data(contentsOf: url))
  }

  public static func appendEvent(_ event: String, runID: UUID?, root: URL) throws {
    let record: [String: String] = [
      "at": ISO8601DateFormatter().string(from: Date()),
      "event": event,
      "runID": runID?.uuidString ?? "",
      "pid": String(getpid()),
    ]
    var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    data.append(0x0a)
    let url = F03Paths.journal(root)
    if !FileManager.default.fileExists(atPath: url.path) {
      guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
        throw F03Error.io("create journal failed")
      }
      _ = chmod(url.path, 0o600)
    }
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
    try handle.close()
  }

  public static func writeToken(_ token: String, root: URL) throws {
    let url = F03Paths.token(root)
    guard FileManager.default.createFile(atPath: url.path, contents: Data((token + "\n").utf8))
    else {
      throw F03Error.io("create token failed")
    }
    guard chmod(url.path, 0o600) == 0 else {
      throw F03Error.io("chmod token failed: \(String(cString: strerror(errno)))")
    }
  }

  public static func readToken(root: URL) throws -> String {
    try String(contentsOf: F03Paths.token(root), encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
