#if os(macOS)
  import Darwin
  import Foundation
  import KoalaF06Core

  public enum F07SharedHelperError: Error, CustomStringConvertible {
    case system(String, Int32)
    case invalid(String)

    public var description: String {
      switch self {
      case .system(let operation, let code):
        "\(operation) failed: \(String(cString: strerror(code))) (\(code))"
      case .invalid(let message): message
      }
    }
  }

  private struct F07ManifestItem: Encodable {
    let sessionID: String
    let packetFD: Int32
    let policy: F06Policy
  }

  private struct F07Manifest: Encodable {
    let schemaVersion = 1
    let sessions: [F07ManifestItem]
  }

  public final class F07SharedHelperProcess: @unchecked Sendable {
    public let pid: pid_t
    public let vmFileDescriptors: [Int32]
    public let sessionIDs: [String]
    public let eventsURL: URL
    public let stderrURL: URL
    private var controlWriter: Int32
    private var waited = false

    public static func launch(
      executable: URL, policies: [F06Policy], evidenceDirectory: URL
    ) throws -> F07SharedHelperProcess {
      guard !policies.isEmpty, policies.count <= 256 else {
        throw F07SharedHelperError.invalid("shared helper requires 1...256 policies")
      }
      let childBase: Int32 = 100
      var pairs: [[Int32]] = []
      do {
        for _ in policies {
          var pair: [Int32] = [-1, -1]
          guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            throw F07SharedHelperError.system("socketpair", errno)
          }
          for descriptor in pair {
            try markCloseOnExec(descriptor)
            var send = Int32(1 << 20)
            var receive = Int32(4 << 20)
            guard
              setsockopt(
                descriptor, SOL_SOCKET, SO_SNDBUF, &send,
                socklen_t(MemoryLayout.size(ofValue: send))) == 0,
              setsockopt(
                descriptor, SOL_SOCKET, SO_RCVBUF, &receive,
                socklen_t(MemoryLayout.size(ofValue: receive))) == 0
            else { throw F07SharedHelperError.system("setsockopt", errno) }
          }
          pairs.append(pair)
        }
        var control: [Int32] = [-1, -1]
        guard pipe(&control) == 0 else {
          throw F07SharedHelperError.system("control pipe", errno)
        }
        for descriptor in control { try markCloseOnExec(descriptor) }

        try FileManager.default.createDirectory(
          at: evidenceDirectory, withIntermediateDirectories: true)
        let events = evidenceDirectory.appendingPathComponent("shared-events.jsonl")
        let stderr = evidenceDirectory.appendingPathComponent("shared-stderr.log")
        let manifestURL = evidenceDirectory.appendingPathComponent("shared-manifest.json")
        let eventFD = open(events.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        let stderrFD = open(stderr.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard eventFD >= 0, stderrFD >= 0 else {
          throw F07SharedHelperError.system("open evidence", errno)
        }
        try markCloseOnExec(eventFD)
        try markCloseOnExec(stderrFD)

        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else {
          throw F07SharedHelperError.invalid("spawn actions init failed")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (source, destination) in [(control[0], 0), (eventFD, 1), (stderrFD, 2)] {
          guard posix_spawn_file_actions_adddup2(&actions, source, Int32(destination)) == 0 else {
            throw F07SharedHelperError.invalid("spawn stdio dup2 failed")
          }
        }
        for index in policies.indices {
          guard
            posix_spawn_file_actions_adddup2(
              &actions, pairs[index][1], childBase + Int32(index)) == 0
          else { throw F07SharedHelperError.invalid("spawn packet dup2 failed") }
        }
        let childSources = [control[0], eventFD, stderrFD] + pairs.map { $0[1] }
        let childTargets = Set([Int32(0), 1, 2] + policies.indices.map { childBase + Int32($0) })
        for descriptor in childSources where !childTargets.contains(descriptor) {
          _ = posix_spawn_file_actions_addclose(&actions, descriptor)
        }
        for descriptor in [control[1]] + pairs.map({ $0[0] }) {
          if !childTargets.contains(descriptor) {
            _ = posix_spawn_file_actions_addclose(&actions, descriptor)
          }
        }

        let arguments = [executable.path, "--session-count", "\(policies.count)"]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv where pointer != nil { free(pointer) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, executable.path, &actions, nil, &argv, environ)
        guard result == 0 else { throw F07SharedHelperError.system("posix_spawn", result) }

        close(control[0]); close(eventFD); close(stderrFD)
        for pair in pairs { close(pair[1]) }
        let items = policies.enumerated().map { index, policy in
          F07ManifestItem(
            sessionID: policy.runID, packetFD: childBase + Int32(index), policy: policy)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var manifest = try encoder.encode(F07Manifest(sessions: items))
        manifest.append(0x0a)
        try manifest.write(to: manifestURL, options: .atomic)
        try writeAll(control[1], manifest)
        return F07SharedHelperProcess(
          pid: child, vmFileDescriptors: pairs.map { $0[0] },
          sessionIDs: policies.map(\.runID), eventsURL: events, stderrURL: stderr,
          controlWriter: control[1])
      } catch {
        for pair in pairs { for descriptor in pair where descriptor >= 0 { close(descriptor) } }
        throw error
      }
    }

    private init(
      pid: pid_t, vmFileDescriptors: [Int32], sessionIDs: [String],
      eventsURL: URL, stderrURL: URL, controlWriter: Int32
    ) {
      self.pid = pid
      self.vmFileDescriptors = vmFileDescriptors
      self.sessionIDs = sessionIDs
      self.eventsURL = eventsURL
      self.stderrURL = stderrURL
      self.controlWriter = controlWriter
    }

    public func send(
      sessionID: String, command: String, routeRevision: UInt64 = 0,
      digest: String = "", prefixes: [String] = []
    ) throws {
      let object: [String: Any] = [
        "schemaVersion": 1, "sessionID": sessionID, "command": command,
        "routeRevision": routeRevision, "policyDigest": digest,
        "prohibitedPrefixes": prefixes,
      ]
      var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      data.append(0x0a)
      try Self.writeAll(controlWriter, data)
    }

    public func events() throws -> [[String: Any]] {
      guard FileManager.default.fileExists(atPath: eventsURL.path) else { return [] }
      return try String(contentsOf: eventsURL, encoding: .utf8).split(separator: "\n").map {
        let value = try JSONSerialization.jsonObject(with: Data($0.utf8))
        guard let event = value as? [String: Any] else {
          throw F07SharedHelperError.invalid("shared event is not an object")
        }
        return event
      }
    }

    public func waitForReady(count: Int, timeout: Duration = .seconds(20)) async throws {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: timeout)
      repeat {
        if try events().filter({ $0["kind"] as? String == "ready" }).count == count {
          return
        }
        try await Task.sleep(for: .milliseconds(100))
      } while clock.now < deadline
      throw F07SharedHelperError.invalid("timed out waiting for \(count) shared sessions")
    }

    public func killHelper() {
      _ = Darwin.kill(pid, SIGKILL)
      closeControl()
    }

    public func closeControl() {
      if controlWriter >= 0 { close(controlWriter); controlWriter = -1 }
    }

    @discardableResult
    public func wait() -> Int32 {
      if waited { return 0 }
      var status: Int32 = 0
      _ = waitpid(pid, &status, 0)
      waited = true
      return status
    }

    deinit {
      closeControl()
      for descriptor in vmFileDescriptors { close(descriptor) }
      if !waited { _ = Darwin.kill(pid, SIGTERM); _ = wait() }
    }

    private static func writeAll(_ descriptor: Int32, _ data: Data) throws {
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let count = Darwin.write(
            descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
          if count < 0 { throw F07SharedHelperError.system("write", errno) }
          offset += count
        }
      }
    }

    private static func markCloseOnExec(_ descriptor: Int32) throws {
      let flags = fcntl(descriptor, F_GETFD)
      guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
        throw F07SharedHelperError.system("fcntl(FD_CLOEXEC)", errno)
      }
    }
  }
#endif
