#if os(macOS)
  import Darwin
  import Foundation
  import KoalaF06Core

  public final class F09NetworkSession: @unchecked Sendable {
    public let pid: pid_t
    public let vmDescriptor: Int32
    public private(set) var workerControlDescriptor: Int32
    public let packetIdentity: String
    public let eventsURL: URL
    private var waited = false

    public static func launch(
      executable: URL, policy: F06Policy, evidenceDirectory: URL
    ) throws -> F09NetworkSession {
      var packet: [Int32] = [-1, -1]
      var control: [Int32] = [-1, -1]
      var policyPipe: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &packet) == 0,
        pipe(&control) == 0,
        pipe(&policyPipe) == 0
      else { throw F09Error.system("network descriptor creation", errno) }
      for descriptor in packet + control + policyPipe {
        try F09Spawner.markCloseOnExec(descriptor)
      }
      let events = evidenceDirectory.appendingPathComponent("helper-events.jsonl")
      let errors = evidenceDirectory.appendingPathComponent("helper-stderr.log")
      let eventFD = open(events.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      let errorFD = open(errors.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
      guard eventFD >= 0, errorFD >= 0 else { throw F09Error.system("helper evidence", errno) }

      var actions: posix_spawn_file_actions_t? = nil
      var attributes: posix_spawnattr_t? = nil
      posix_spawn_file_actions_init(&actions)
      posix_spawnattr_init(&attributes)
      defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
      }
      guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
        throw F09Error.invalid("helper CLOEXEC_DEFAULT failed")
      }
      let requested = [
        (packet[1], 3), (control[0], 4), (policyPipe[0], 5), (eventFD, 1), (errorFD, 2),
      ]
      var temporary: [Int32] = []
      let mappings = try requested.map { mapping -> (Int32, Int32) in
        let source = fcntl(mapping.0, F_DUPFD_CLOEXEC, 64)
        guard source >= 0 else { throw F09Error.system("duplicate helper descriptor", errno) }
        temporary.append(source)
        return (source, Int32(mapping.1))
      }
      defer { for descriptor in temporary { close(descriptor) } }
      for mapping in mappings {
        guard posix_spawn_file_actions_adddup2(&actions, mapping.0, Int32(mapping.1)) == 0 else {
          throw F09Error.invalid("helper descriptor mapping failed")
        }
      }
      let args = [executable.path, "--packet-fd", "3", "--control-fd", "4", "--policy-fd", "5"]
      var argv = args.map { strdup($0) as UnsafeMutablePointer<CChar>? }
      argv.append(nil)
      defer { for pointer in argv where pointer != nil { free(pointer) } }
      let environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"]
      var envp = environment.map { strdup($0) as UnsafeMutablePointer<CChar>? }
      envp.append(nil)
      defer { for pointer in envp where pointer != nil { free(pointer) } }
      var pid: pid_t = 0
      let result = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp)
      guard result == 0 else { throw F09Error.system("spawn network helper", result) }
      close(packet[1]); close(control[0]); close(policyPipe[0]); close(eventFD); close(errorFD)
      var data = try F09JSON.encoder.encode(policy)
      data.append(0x0a)
      try F09JSON.writeAll(data, descriptor: policyPipe[1])
      close(policyPipe[1])
      return F09NetworkSession(
        pid: pid, vmDescriptor: packet[0], workerControlDescriptor: control[1],
        packetIdentity: try identity(packet[0]), eventsURL: events)
    }

    private init(
      pid: pid_t, vmDescriptor: Int32, workerControlDescriptor: Int32,
      packetIdentity: String, eventsURL: URL
    ) {
      self.pid = pid
      self.vmDescriptor = vmDescriptor
      self.workerControlDescriptor = workerControlDescriptor
      self.packetIdentity = packetIdentity
      self.eventsURL = eventsURL
    }

    public func waitForReady() async throws {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(10))
      repeat {
        if let text = try? String(contentsOf: eventsURL, encoding: .utf8),
          text.contains("\"kind\":\"ready\"")
        { return }
        try await Task.sleep(for: .milliseconds(100))
      } while clock.now < deadline
      throw F09Error.assertion("network helper did not become ready")
    }

    @discardableResult
    public func wait() -> Int32 {
      if waited { return 0 }
      var status: Int32 = 0
      _ = waitpid(pid, &status, 0)
      waited = true
      return status
    }

    public func terminate() {
      _ = kill(pid, SIGTERM)
      _ = wait()
    }

    public func closeParentControl() {
      if workerControlDescriptor >= 0 {
        close(workerControlDescriptor)
        workerControlDescriptor = -1
      }
    }

    deinit {
      close(vmDescriptor)
      closeParentControl()
      if !waited { terminate() }
    }

    private static func identity(_ descriptor: Int32) throws -> String {
      var value = stat()
      guard fstat(descriptor, &value) == 0 else { throw F09Error.system("fstat socket", errno) }
      return "\(value.st_dev):\(value.st_ino):\(value.st_gen)"
    }
  }
#endif
