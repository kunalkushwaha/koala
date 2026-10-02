#if os(macOS)
  import Darwin
  import Foundation

  public enum F06HelperError: Error, CustomStringConvertible {
    case system(String, Int32)
    case invalid(String)

    public var description: String {
      switch self {
      case .system(let operation, let code): "\(operation) failed: \(String(cString: strerror(code))) (\(code))"
      case .invalid(let message): message
      }
    }
  }

  public final class F06HelperProcess: @unchecked Sendable {
    public let pid: pid_t
    public let vmFileDescriptor: Int32
    public let eventsURL: URL
    public let stderrURL: URL
    private var controlWriter: Int32
    private var waited = false

    public static func launch(
      executable: URL,
      policy: F06Policy,
      evidenceDirectory: URL
    ) throws -> F06HelperProcess {
      var packet: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &packet) == 0 else {
        throw F06HelperError.system("socketpair", errno)
      }
      do {
        for descriptor in packet {
          try markCloseOnExec(descriptor)
          var send = Int32(1 << 20)
          var receive = Int32(4 << 20)
          guard setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &send, socklen_t(MemoryLayout.size(ofValue: send))) == 0,
            setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receive, socklen_t(MemoryLayout.size(ofValue: receive))) == 0
          else { throw F06HelperError.system("setsockopt", errno) }
        }
        var control: [Int32] = [-1, -1]
        var policyPipe: [Int32] = [-1, -1]
        guard pipe(&control) == 0 else { throw F06HelperError.system("control pipe", errno) }
        guard pipe(&policyPipe) == 0 else { throw F06HelperError.system("policy pipe", errno) }
        for descriptor in control + policyPipe { try markCloseOnExec(descriptor) }

        let events = evidenceDirectory.appendingPathComponent("helper-events.jsonl")
        let stderr = evidenceDirectory.appendingPathComponent("helper-stderr.log")
        let policyEvidence = evidenceDirectory.appendingPathComponent("policy.json")
        let policyEvidenceEncoder = JSONEncoder()
        policyEvidenceEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var policyEvidenceData = try policyEvidenceEncoder.encode(policy)
        policyEvidenceData.append(0x0a)
        try policyEvidenceData.write(to: policyEvidence, options: .atomic)
        let eventFD = open(events.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        let stderrFD = open(stderr.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard eventFD >= 0, stderrFD >= 0 else { throw F06HelperError.system("open evidence", errno) }
        try markCloseOnExec(eventFD)
        try markCloseOnExec(stderrFD)

        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw F06HelperError.invalid("spawn actions init failed") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (source, destination) in [(packet[1], 3), (control[0], 4), (policyPipe[0], 5), (eventFD, 1), (stderrFD, 2)] {
          guard posix_spawn_file_actions_adddup2(&actions, source, Int32(destination)) == 0 else {
            throw F06HelperError.invalid("spawn dup2 failed")
          }
        }
        for descriptor in [packet[0], control[1], policyPipe[1]] {
          // A newly opened parent-side descriptor can itself be 3, 4, or 5.
          // After the dup2 actions that number names a child target, so closing
          // it here would close the inherited target rather than the original.
          if descriptor > 5 {
            _ = posix_spawn_file_actions_addclose(&actions, descriptor)
          }
        }

        let argumentStrings: [String] = [
          executable.path, "--packet-fd", "3", "--control-fd", "4", "--policy-fd", "5",
        ]
        var argv: [UnsafeMutablePointer<CChar>?] = argumentStrings.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv where pointer != nil { free(pointer) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, executable.path, &actions, nil, &argv, environ)
        guard result == 0 else { throw F06HelperError.system("posix_spawn", result) }

        close(packet[1]); close(control[0]); close(policyPipe[0]); close(eventFD); close(stderrFD)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(policy)
        data.append(0x0a)
        try writeAll(policyPipe[1], data)
        close(policyPipe[1])
        return F06HelperProcess(
          pid: child, vmFileDescriptor: packet[0], eventsURL: events, stderrURL: stderr,
          controlWriter: control[1]
        )
      } catch {
        for descriptor in packet where descriptor >= 0 { close(descriptor) }
        throw error
      }
    }

    private init(
      pid: pid_t, vmFileDescriptor: Int32, eventsURL: URL, stderrURL: URL,
      controlWriter: Int32
    ) {
      self.pid = pid
      self.vmFileDescriptor = vmFileDescriptor
      self.eventsURL = eventsURL
      self.stderrURL = stderrURL
      self.controlWriter = controlWriter
    }

    public func send(command: String, routeRevision: UInt64 = 0, digest: String = "", prefixes: [String] = []) throws {
      let object: [String: Any] = [
        "command": command, "routeRevision": routeRevision, "policyDigest": digest,
        "prohibitedPrefixes": prefixes,
      ]
      var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      data.append(0x0a)
      try Self.writeAll(controlWriter, data)
    }

    public func waitForEvent(
      _ kind: String,
      minimumCount: Int = 1,
      timeout: Duration = .seconds(10)
    ) async throws -> [[String: Any]] {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: timeout)
      repeat {
        let records = try events()
        if records.filter({ $0["kind"] as? String == kind }).count >= minimumCount {
          return records
        }
        try await Task.sleep(for: .milliseconds(100))
      } while clock.now < deadline
      throw F06HelperError.invalid("timed out waiting for helper event \(kind)")
    }

    public func events() throws -> [[String: Any]] {
      guard FileManager.default.fileExists(atPath: eventsURL.path) else { return [] }
      let text = try String(contentsOf: eventsURL, encoding: .utf8)
      return try text.split(separator: "\n").map { line in
        let value = try JSONSerialization.jsonObject(with: Data(line.utf8))
        guard let object = value as? [String: Any] else { throw F06HelperError.invalid("event is not an object") }
        return object
      }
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
      close(vmFileDescriptor)
      if !waited { _ = Darwin.kill(pid, SIGTERM); _ = wait() }
    }

    private static func writeAll(_ descriptor: Int32, _ data: Data) throws {
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
          if count < 0 { throw F06HelperError.system("write", errno) }
          offset += count
        }
      }
    }

    private static func markCloseOnExec(_ descriptor: Int32) throws {
      let flags = fcntl(descriptor, F_GETFD)
      guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
        throw F06HelperError.system("fcntl(FD_CLOEXEC)", errno)
      }
    }
  }
#endif
