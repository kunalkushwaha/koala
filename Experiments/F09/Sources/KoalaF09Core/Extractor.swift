import Darwin
import Foundation

public enum F09Extractor {
  public struct Entry: Codable, Sendable {
    public let path: String
    public let contents: String

    public init(path: String, contents: String) {
      self.path = path
      self.contents = contents
    }
  }

  public static func validate(path: String) throws -> [String] {
    guard !path.isEmpty, !path.hasPrefix("/") else {
      throw F09Error.invalid("archive path must be relative")
    }
    let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
      throw F09Error.invalid("archive path contains an invalid component")
    }
    return components
  }

  public static func extract(inputDescriptor: Int32, directoryDescriptor: Int32) throws -> [String] {
    let entries = try F09JSON.decoder.decode(
      [Entry].self, from: F09Authority.read(descriptor: inputDescriptor))
    var seen = Set<String>()
    var written: [String] = []
    for entry in entries {
      let components = try validate(path: entry.path)
      guard seen.insert(entry.path).inserted else {
        throw F09Error.invalid("duplicate archive path")
      }
      var parent = dup(directoryDescriptor)
      guard parent >= 0 else { throw F09Error.system("dup staging directory", errno) }
      defer { close(parent) }
      for component in components.dropLast() {
        if mkdirat(parent, component, 0o700) != 0, errno != EEXIST {
          throw F09Error.system("mkdirat", errno)
        }
        let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw F09Error.system("openat directory", errno) }
        close(parent)
        parent = next
      }
      guard let name = components.last else { throw F09Error.invalid("empty archive path") }
      let output = openat(
        parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw F09Error.system("openat output", errno) }
      do {
        try F09JSON.writeAll(Data(entry.contents.utf8), descriptor: output)
        close(output)
      } catch {
        close(output)
        throw error
      }
      written.append(entry.path)
    }
    return written
  }

  public static func plan(inputDescriptor: Int32) throws -> [String] {
    let entries = try F09JSON.decoder.decode(
      [Entry].self, from: F09Authority.read(descriptor: inputDescriptor))
    var seen = Set<String>()
    for entry in entries {
      _ = try validate(path: entry.path)
      guard seen.insert(entry.path).inserted else {
        throw F09Error.invalid("duplicate archive path")
      }
    }
    return entries.map(\.path)
  }

  public static func extractToFiles(
    inputDescriptor: Int32, outputs: [String: Int32]
  ) throws -> [String] {
    let entries = try F09JSON.decoder.decode(
      [Entry].self, from: F09Authority.read(descriptor: inputDescriptor))
    let planned = try plan(inputDescriptor: inputDescriptor)
    guard Set(planned) == Set(outputs.keys), planned.count == outputs.count else {
      throw F09Error.invalid("output descriptor map does not match archive plan")
    }
    for entry in entries {
      guard let descriptor = outputs[entry.path] else {
        throw F09Error.invalid("missing output descriptor")
      }
      guard ftruncate(descriptor, 0) == 0, lseek(descriptor, 0, SEEK_SET) >= 0 else {
        throw F09Error.system("prepare output descriptor", errno)
      }
      try F09JSON.writeAll(Data(entry.contents.utf8), descriptor: descriptor)
    }
    return planned
  }
}
