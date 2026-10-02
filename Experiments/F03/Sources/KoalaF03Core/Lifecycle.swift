import Darwin
import Foundation
import KoalaF02Core
import Synchronization

public enum F03Lifecycle {
  public static func authorize(runDirectory: URL, artifactDirectory: URL) throws -> F03Authorization
  {
    try F03Files.prepareRunDirectory(runDirectory)
    let authorizationURL = F03Paths.authorization(runDirectory)
    let consumedURL = F03Paths.consumedAuthorization(runDirectory)
    let stateURL = F03Paths.state(runDirectory)
    guard !FileManager.default.fileExists(atPath: authorizationURL.path),
      !FileManager.default.fileExists(atPath: consumedURL.path),
      !FileManager.default.fileExists(atPath: stateURL.path)
    else {
      throw F03Error.invalid("run directory already contains an authorization or state")
    }
    let authorization = F03Authorization(
      runID: UUID(),
      artifactDirectory: artifactDirectory.path
    )
    try F03Files.writeToken(try F03Crypto.randomToken(), root: runDirectory)
    try F03Files.writeNewJSON(authorization, to: authorizationURL)
    try F03Files.appendEvent("authorized", runID: authorization.runID, root: runDirectory)
    return authorization
  }

  public static func runManager(
    runDirectory: URL,
    executable: URL
  ) async throws {
    try F03Files.prepareRunDirectory(runDirectory)
    let runID = try await reconcileOrStart(runDirectory: runDirectory, executable: executable)
    try F03Files.appendEvent("manager-ready", runID: runID, root: runDirectory)
    let signal = await terminationSignal()
    try F03Files.appendEvent("manager-signal-\(signal)", runID: runID, root: runDirectory)
    if let state = try? F03Files.readJSON(F03RunState.self, from: F03Paths.state(runDirectory)),
      state.phase == .ready
    {
      let token = try F03Files.readToken(root: runDirectory)
      _ = try? F03Control.request(operation: "stop", state: state, token: token)
      for _ in 0..<100 where F03Control.processAlive(state.workerPID) {
        try await Task.sleep(for: .milliseconds(100))
      }
      if F03Control.processAlive(state.workerPID) {
        try F03Files.appendEvent("worker-stop-timeout", runID: state.runID, root: runDirectory)
      } else {
        try F03Files.appendEvent("worker-stopped", runID: state.runID, root: runDirectory)
      }
    }
  }

  public static func runWorker(
    runDirectory: URL,
    artifactDirectory: URL,
    runID: UUID,
    executable: URL
  ) async throws {
    try F03Files.prepareRunDirectory(runDirectory)
    let token = try F03Files.readToken(root: runDirectory)
    let disk = F03Paths.disk(runDirectory)
    let bundle = try F02ArtifactBundle.load(from: artifactDirectory)
    if !FileManager.default.fileExists(atPath: disk.path) {
      try FileManager.default.copyItem(at: bundle.writableBlock, to: disk)
    }
    let leasePath = F03Paths.lease(runDirectory).path
    let lease = open(leasePath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lease >= 0 else {
      throw F03Error.io("open disk lease sidecar failed: \(String(cString: strerror(errno)))")
    }
    guard flock(lease, LOCK_EX | LOCK_NB) == 0 else {
      Darwin.close(lease)
      throw F03Error.io("writable disk already has an owner")
    }
    defer {
      _ = flock(lease, LOCK_UN)
      Darwin.close(lease)
    }

    let helperPipe = Pipe()
    let helper = Process()
    helper.executableURL = executable
    helper.arguments = ["helper", "--run-dir", runDirectory.path]
    helper.environment = minimalEnvironment()
    helper.standardInput = helperPipe
    try helper.run()

    let state = F03RunState(
      runID: runID,
      workerPID: getpid(),
      helperPID: helper.processIdentifier,
      phase: .ready,
      socketPath: F03Paths.socket(runDirectory).path,
      diskPath: disk.path
    )
    let activity = ProcessInfo.processInfo.beginActivity(
      options: .userInitiatedAllowingIdleSystemSleep,
      reason: "Koala F03 active microVM lifecycle proof"
    )
    let guest: F02LongRunningGuest
    do {
      guest = try await F02LongRunningGuest.start(
        id: "f03-\(runID.uuidString.lowercased())",
        bundle: bundle,
        writableBlock: disk,
        bootLog: runDirectory.appendingPathComponent("worker.serial.log")
      )
    } catch {
      ProcessInfo.processInfo.endActivity(activity)
      try? helperPipe.fileHandleForWriting.close()
      helper.waitUntilExit()
      throw error
    }
    try F03Files.writeJSON(state, to: F03Paths.state(runDirectory))
    try F03Files.appendEvent("worker-ready", runID: runID, root: runDirectory)

    do {
      try await Task.detached {
        try F03Control.serve(
          state: state,
          token: token,
          helperAlive: { F03Control.processAlive(helper.processIdentifier) }
        )
      }.value
    } catch {
      try? await guest.stop()
      ProcessInfo.processInfo.endActivity(activity)
      try? helperPipe.fileHandleForWriting.close()
      helper.waitUntilExit()
      throw error
    }

    try F03Files.appendEvent("worker-stopping", runID: runID, root: runDirectory)
    try await guest.stop()
    ProcessInfo.processInfo.endActivity(activity)
    try helperPipe.fileHandleForWriting.close()
    helper.waitUntilExit()
    let stopped = F03RunState(
      runID: runID,
      workerPID: getpid(),
      helperPID: helper.processIdentifier,
      phase: .stopped,
      socketPath: state.socketPath,
      diskPath: state.diskPath
    )
    try F03Files.writeJSON(stopped, to: F03Paths.state(runDirectory))
    try F03Files.appendEvent("worker-stopped-clean", runID: runID, root: runDirectory)
  }

  public static func runHelper(runDirectory: URL) throws {
    try F03Files.appendEvent("helper-ready", runID: nil, root: runDirectory)
    var byte: UInt8 = 0
    while true {
      let result = Darwin.read(STDIN_FILENO, &byte, 1)
      if result == 0 { break }
      if result < 0, errno != EINTR { break }
    }
    try F03Files.appendEvent("helper-eof", runID: nil, root: runDirectory)
  }

  public static func status(runDirectory: URL) throws -> F03ControlResponse {
    let state = try F03Files.readJSON(F03RunState.self, from: F03Paths.state(runDirectory))
    let token = try F03Files.readToken(root: runDirectory)
    return try F03Control.request(operation: "status", state: state, token: token)
  }

  public static func stop(runDirectory: URL) throws -> F03ControlResponse {
    let state = try F03Files.readJSON(F03RunState.self, from: F03Paths.state(runDirectory))
    let token = try F03Files.readToken(root: runDirectory)
    return try F03Control.request(operation: "stop", state: state, token: token)
  }

  public static func leaseObservation(runDirectory: URL) throws -> F03LeaseObservation {
    let path = F03Paths.lease(runDirectory).path
    let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw F03Error.io("open lease probe failed: \(String(cString: strerror(errno)))")
    }
    defer { Darwin.close(descriptor) }
    let available = flock(descriptor, LOCK_EX | LOCK_NB) == 0
    if available { _ = flock(descriptor, LOCK_UN) }
    return F03LeaseObservation(available: available, path: path)
  }

  private static func reconcileOrStart(
    runDirectory: URL,
    executable: URL
  ) async throws -> UUID? {
    let stateURL = F03Paths.state(runDirectory)
    if FileManager.default.fileExists(atPath: stateURL.path) {
      let state = try F03Files.readJSON(F03RunState.self, from: stateURL)
      if state.phase == .stopped || state.phase == .interrupted {
        try F03Files.appendEvent("manager-no-autoboot", runID: state.runID, root: runDirectory)
        return state.runID
      }
      let token = try F03Files.readToken(root: runDirectory)
      for _ in 0..<100 {
        if let response = try? F03Control.request(operation: "status", state: state, token: token),
          response.runID == state.runID
        {
          try F03Files.appendEvent("manager-reattached", runID: state.runID, root: runDirectory)
          return state.runID
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      if FileManager.default.fileExists(atPath: state.diskPath),
        (try? leaseObservation(runDirectory: runDirectory).available) == true
      {
        let interrupted = F03RunState(
          runID: state.runID,
          workerPID: state.workerPID,
          helperPID: state.helperPID,
          phase: .interrupted,
          socketPath: state.socketPath,
          diskPath: state.diskPath
        )
        try F03Files.writeJSON(interrupted, to: stateURL)
        try F03Files.appendEvent(
          "manager-marked-interrupted", runID: state.runID, root: runDirectory)
      } else {
        let uncertain = F03RunState(
          runID: state.runID,
          workerPID: state.workerPID,
          helperPID: state.helperPID,
          phase: .terminationUncertain,
          socketPath: state.socketPath,
          diskPath: state.diskPath
        )
        try F03Files.writeJSON(uncertain, to: stateURL)
        try F03Files.appendEvent(
          "manager-termination-uncertain", runID: state.runID, root: runDirectory)
      }
      return state.runID
    }

    let authorizationURL = F03Paths.authorization(runDirectory)
    guard FileManager.default.fileExists(atPath: authorizationURL.path) else {
      try F03Files.appendEvent("manager-no-authorization", runID: nil, root: runDirectory)
      return nil
    }
    let authorization = try F03Files.readJSON(F03Authorization.self, from: authorizationURL)
    guard authorization.schemaVersion == 1 else {
      throw F03Error.invalid("unsupported authorization schema")
    }
    try FileManager.default.moveItem(
      at: authorizationURL,
      to: F03Paths.consumedAuthorization(runDirectory)
    )
    let starting = F03RunState(
      runID: authorization.runID,
      workerPID: 0,
      helperPID: 0,
      phase: .starting,
      socketPath: F03Paths.socket(runDirectory).path,
      diskPath: F03Paths.disk(runDirectory).path
    )
    try F03Files.writeJSON(starting, to: stateURL)

    let worker = Process()
    worker.executableURL = executable
    worker.arguments = [
      "worker",
      "--run-dir", runDirectory.path,
      "--artifact-dir", authorization.artifactDirectory,
      "--run-id", authorization.runID.uuidString,
      "--executable", executable.path,
    ]
    worker.environment = minimalEnvironment()
    try worker.run()
    try F03Files.appendEvent(
      "manager-spawned-worker", runID: authorization.runID, root: runDirectory)

    for _ in 0..<300 {
      if let state = try? F03Files.readJSON(F03RunState.self, from: stateURL),
        state.phase == .ready,
        (try? F03Control.request(
          operation: "status",
          state: state,
          token: F03Files.readToken(root: runDirectory)
        )) != nil
      {
        try F03Files.appendEvent(
          "manager-authenticated-worker", runID: state.runID, root: runDirectory)
        return state.runID
      }
      if !worker.isRunning {
        throw F03Error.io("worker exited before readiness with status \(worker.terminationStatus)")
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw F03Error.io("worker did not become ready within 30 seconds")
  }

  private static func minimalEnvironment() -> [String: String] {
    [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "TMPDIR": NSTemporaryDirectory(),
    ]
  }

  private static func terminationSignal() async -> Int32 {
    await withCheckedContinuation { continuation in
      signal(SIGTERM, SIG_IGN)
      signal(SIGINT, SIG_IGN)
      let resumed = Mutex(false)
      let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
      let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
      let finish: @Sendable (Int32) -> Void = { value in
        let shouldResume = resumed.withLock { state in
          guard !state else { return false }
          state = true
          return true
        }
        guard shouldResume else { return }
        term.cancel()
        interrupt.cancel()
        continuation.resume(returning: value)
      }
      term.setEventHandler { finish(SIGTERM) }
      interrupt.setEventHandler { finish(SIGINT) }
      term.resume()
      interrupt.resume()
    }
  }
}
