import Darwin
import Foundation

public struct F09SpawnResult: Sendable {
  public let pid: pid_t
  public let status: Int32
}

public enum F09Spawner {
  public static func run(
    executable: URL,
    arguments: [String],
    descriptors: [(source: Int32, target: Int32)],
    stdout: Int32,
    stderr: Int32,
    environment: [String: String],
    afterSpawn: ((pid_t) -> Void)? = nil
  ) throws -> F09SpawnResult {
    var actions: posix_spawn_file_actions_t? = nil
    var attributes: posix_spawnattr_t? = nil
    guard posix_spawn_file_actions_init(&actions) == 0 else {
      throw F09Error.invalid("posix_spawn file actions initialization failed")
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else {
      throw F09Error.invalid("posix_spawn attributes initialization failed")
    }
    defer { posix_spawnattr_destroy(&attributes) }

    let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
    guard posix_spawnattr_setflags(&attributes, flags) == 0 else {
      throw F09Error.invalid("POSIX_SPAWN_CLOEXEC_DEFAULT is unavailable")
    }
    let requested = descriptors + [(stdout, 1), (stderr, 2)]
    var temporary: [Int32] = []
    let mappings = try requested.map { mapping -> (source: Int32, target: Int32) in
      let source = fcntl(mapping.source, F_DUPFD_CLOEXEC, 64)
      guard source >= 0 else { throw F09Error.system("duplicate spawn descriptor", errno) }
      temporary.append(source)
      return (source, mapping.target)
    }
    defer { for descriptor in temporary { close(descriptor) } }
    for mapping in mappings {
      guard posix_spawn_file_actions_adddup2(&actions, mapping.source, mapping.target) == 0 else {
        throw F09Error.invalid("posix_spawn descriptor mapping failed")
      }
    }

    let argumentStrings = [executable.path] + arguments
    var argv = argumentStrings.map { strdup($0) as UnsafeMutablePointer<CChar>? }
    argv.append(nil)
    defer { for pointer in argv where pointer != nil { free(pointer) } }
    let environmentStrings = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    var envp = environmentStrings.map { strdup($0) as UnsafeMutablePointer<CChar>? }
    envp.append(nil)
    defer { for pointer in envp where pointer != nil { free(pointer) } }

    var pid: pid_t = 0
    let result = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp)
    for descriptor in temporary { close(descriptor) }
    temporary.removeAll()
    guard result == 0 else { throw F09Error.system("posix_spawn", result) }
    afterSpawn?(pid)
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 {
      if errno == EINTR { continue }
      throw F09Error.system("waitpid", errno)
    }
    return F09SpawnResult(pid: pid, status: status)
  }

  public static func openDescriptors(limit: Int32 = 64) -> [Int32] {
    (0..<limit).filter { fcntl($0, F_GETFD) >= 0 }
  }

  public static func markCloseOnExec(_ descriptor: Int32) throws {
    let flags = fcntl(descriptor, F_GETFD)
    guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
      throw F09Error.system("fcntl(FD_CLOEXEC)", errno)
    }
  }
}
