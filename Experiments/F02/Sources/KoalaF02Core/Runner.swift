#if os(macOS)
  import Containerization
  import Foundation
  import NIOCore
  import NIOPosix
  @preconcurrency import Virtualization

  private final class BoundedWriter: Writer {
    let buffer: F02BoundedBuffer

    init(limit: Int) {
      self.buffer = F02BoundedBuffer(limit: limit)
    }

    func write(_ data: Data) throws {
      buffer.append(data)
    }

    func close() throws {}
  }

  public enum F02Runner {
    public static func run(bundle: F02ArtifactBundle, evidenceDirectory: URL) async throws
      -> F02Report
    {
      let fm = FileManager.default
      try fm.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
      try bundle.validateFiles()

      let runWritable = evidenceDirectory.appendingPathComponent("private-overlay.ext4")
      if fm.fileExists(atPath: runWritable.path) {
        try fm.removeItem(at: runWritable)
      }
      try fm.copyItem(at: bundle.writableBlock, to: runWritable)
      let workingBundle = F02ArtifactBundle(
        root: bundle.root,
        kernel: bundle.kernel,
        initBlock: bundle.initBlock,
        baseBlock: bundle.baseBlock,
        writableBlock: runWritable,
        manifest: bundle.manifest
      )

      let marker = "koala-f02-\(UUID().uuidString.lowercased())"
      let first = try await runOnce(
        label: "first",
        marker: marker,
        bundle: workingBundle,
        evidenceDirectory: evidenceDirectory
      )
      guard first.command.exitCode == 0, first.command.stdout.contains(marker) else {
        throw F02Error.assertion("first guest run did not write and echo the marker")
      }

      let second = try await runOnce(
        label: "second",
        marker: marker,
        bundle: workingBundle,
        evidenceDirectory: evidenceDirectory
      )
      guard second.command.exitCode == 0, second.command.stdout.contains("existing:\(marker)")
      else {
        throw F02Error.assertion("second guest run did not observe the persisted marker")
      }

      let nonzeroExit = try await runNonzero(
        marker: marker,
        bundle: workingBundle,
        evidenceDirectory: evidenceDirectory
      )
      guard nonzeroExit == 17 else {
        throw F02Error.assertion("expected guest exit 17, observed \(nonzeroExit)")
      }

      let incompatibleRejected: Bool
      do {
        _ = try F02Compatibility.negotiate(manifest: bundle.manifest, requestedMajor: 99)
        incompatibleRejected = false
      } catch F02CompatibilityError.incompatibleProtocol {
        incompatibleRejected = true
      }

      let neverReady = try await runNeverReady(
        bundle: bundle,
        evidenceDirectory: evidenceDirectory
      )
      let serialURL = evidenceDirectory.appendingPathComponent("never-ready.serial.log")
      let serialSize = (try? Data(contentsOf: serialURL).count) ?? 0
      guard incompatibleRejected else {
        throw F02Error.assertion("incompatible protocol was not rejected before boot")
      }
      guard neverReady.failed else {
        throw F02Error.assertion("never-ready guest was not classified as a readiness failure")
      }
      guard neverReady.termination == .confirmedStopped else {
        throw F02Error.assertion("never-ready guest termination remained uncertain")
      }
      guard serialSize > 0, serialSize <= F02Constants.maximumSerialBytes else {
        throw F02Error.assertion("never-ready serial evidence was empty or exceeded its bound")
      }

      let report = F02Report(
        generatedAt: Date(),
        manifest: bundle.manifest,
        devices: F02DeviceManifest(),
        firstRun: first,
        secondRun: second,
        marker: marker,
        nonzeroExit: nonzeroExit,
        incompatibleRuntimeRejected: incompatibleRejected,
        neverReadyFailed: neverReady.failed,
        neverReadyTermination: neverReady.termination,
        serialTailBytes: min(serialSize, F02Constants.maximumSerialBytes)
      )
      let reportURL = evidenceDirectory.appendingPathComponent("report.json")
      try F02ArtifactPreparer.prettyJSON(report).write(to: reportURL, options: .atomic)
      return report
    }

    private static func runOnce(
      label: String,
      marker: String,
      bundle: F02ArtifactBundle,
      evidenceDirectory: URL
    ) async throws -> F02RunObservation {
      let stdout = BoundedWriter(limit: F02Constants.maximumOutputBytes)
      let stderr = BoundedWriter(limit: F02Constants.maximumOutputBytes)
      let bootLog = evidenceDirectory.appendingPathComponent("\(label).serial.log")
      let argv = [
        "/bin/sh", "-c",
        "mkdir -p /var/lib/koala; if test -f /var/lib/koala/f02-marker; "
          + "then printf 'existing:'; cat /var/lib/koala/f02-marker; "
          + "else printf '%s' '\(marker)' > /var/lib/koala/f02-marker; "
          + "cat /var/lib/koala/f02-marker; fi; printf '\\n'",
      ]
      let container = try makeContainer(
        id: "f02-\(label)",
        argv: argv,
        stdout: stdout,
        stderr: stderr,
        bootLog: bootLog,
        bundle: bundle
      )

      do {
        try await container.create()
        let handshake = try F02Compatibility.negotiate(manifest: bundle.manifest)
        try await container.start()
        let status = try await container.wait(timeoutInSeconds: 20)
        try await container.stop()
        return F02RunObservation(
          handshake: handshake,
          command: F02CommandObservation(
            argv: argv,
            exitCode: status.exitCode,
            stdout: String(decoding: stdout.buffer.snapshot, as: UTF8.self),
            stderr: String(decoding: stderr.buffer.snapshot, as: UTF8.self),
            stdoutDiscardedBytes: stdout.buffer.discardedBytes,
            stderrDiscardedBytes: stderr.buffer.discardedBytes
          ),
          termination: .confirmedStopped
        )
      } catch {
        try? await container.stop()
        throw error
      }
    }

    private static func runNonzero(
      marker: String,
      bundle: F02ArtifactBundle,
      evidenceDirectory: URL
    ) async throws -> Int32 {
      let sink = BoundedWriter(limit: F02Constants.maximumOutputBytes)
      let container = try makeContainer(
        id: "f02-nonzero",
        argv: [
          "/bin/sh", "-c", "test \"$(cat /var/lib/koala/f02-marker)\" = '\(marker)'; exit 17",
        ],
        stdout: sink,
        stderr: sink,
        bootLog: evidenceDirectory.appendingPathComponent("nonzero.serial.log"),
        bundle: bundle
      )
      do {
        try await container.create()
        try await container.start()
        let status = try await container.wait(timeoutInSeconds: 20)
        try await container.stop()
        return status.exitCode
      } catch {
        try? await container.stop()
        throw error
      }
    }

    private static func makeContainer(
      id: String,
      argv: [String],
      stdout: Writer,
      stderr: Writer,
      bootLog: URL,
      bundle: F02ArtifactBundle
    ) throws -> LinuxContainer {
      let kernel = Kernel(path: bundle.kernel, platform: .linuxArm)
      let initfs = Containerization.Mount.block(
        format: "ext4",
        source: bundle.initBlock.path,
        destination: "/",
        options: ["ro"]
      )
      let base = Containerization.Mount.block(
        format: "ext4",
        source: bundle.baseBlock.path,
        destination: "/",
        options: ["ro"]
      )
      let writable = Containerization.Mount.block(
        format: "ext4",
        source: bundle.writableBlock.path,
        destination: "/"
      )
      let vmm = F02VMM(kernel: kernel, initialFilesystem: initfs)
      return try LinuxContainer(
        id,
        rootfs: base,
        writableLayer: writable,
        vmm: vmm,
        vm: VMResources(cpus: 2, memoryInBytes: 512 * 1024 * 1024)
      ) { config in
        config.cpus = 1
        config.memoryInBytes = 256 * 1024 * 1024
        config.process.arguments = argv
        config.process.stdout = stdout
        config.process.stderr = stderr
        config.bootLog = .file(path: bootLog, append: false)
      }
    }

    private static func runNeverReady(
      bundle: F02ArtifactBundle,
      evidenceDirectory: URL
    ) async throws -> (failed: Bool, termination: F02Termination) {
      let fm = FileManager.default
      let invalidInit = evidenceDirectory.appendingPathComponent("never-ready-init.ext4")
      if fm.fileExists(atPath: invalidInit.path) {
        try fm.removeItem(at: invalidInit)
      }
      try fm.copyItem(at: bundle.writableBlock, to: invalidInit)
      let bootLog = evidenceDirectory.appendingPathComponent("never-ready.serial.log")
      let kernel = Kernel(path: bundle.kernel, platform: .linuxArm)
      let initfs = Containerization.Mount.block(
        format: "ext4",
        source: invalidInit.path,
        destination: "/",
        options: ["ro"]
      )
      let group: any EventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
      let vmm = F02VMM(kernel: kernel, initialFilesystem: initfs, group: group)
      let vm = try await vmm.create(
        config: StandardVMConfig(
          configuration: VMConfiguration(
            cpus: 1,
            memoryInBytes: 384 * 1024 * 1024,
            interfaces: [],
            mountsByID: [:],
            bootLog: .file(path: bootLog, append: false)
          )
        )
      )
      guard let vzInstance = vm as? VZVirtualMachineInstance else {
        try? await group.shutdownGracefully()
        try? fm.removeItem(at: invalidInit)
        throw F02Error.assertion("F02 never-ready fixture did not create a VZ instance")
      }
      do {
        try await startVZ(vzInstance)
        try await Task.sleep(for: .seconds(2))
        try await forceStopVZIfNeeded(vzInstance)
        try await group.shutdownGracefully()
      } catch {
        try? await forceStopVZIfNeeded(vzInstance)
        try? await group.shutdownGracefully()
        try? fm.removeItem(at: invalidInit)
        throw error
      }

      let serial = (try? Data(contentsOf: bootLog)) ?? Data()
      let tail = serial.suffix(F02Constants.maximumSerialBytes)
      try Data(tail).write(to: bootLog, options: .atomic)
      let diagnostic = String(decoding: tail, as: UTF8.self)
      let failed =
        diagnostic.contains("Kernel panic")
        && !diagnostic.contains("gRPC API serving on vsock")

      do {
        try fm.removeItem(at: invalidInit)
        return (failed, vzInstance.state == .stopped ? .confirmedStopped : .terminationUncertain)
      } catch {
        return (failed, .terminationUncertain)
      }
    }

    private static func startVZ(_ instance: VZVirtualMachineInstance) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        instance.vmQueue.async {
          instance.vzVirtualMachine.start { result in
            switch result {
            case .success:
              continuation.resume()
            case .failure(let error):
              continuation.resume(throwing: error)
            }
          }
        }
      }
    }

    private static func forceStopVZIfNeeded(_ instance: VZVirtualMachineInstance) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        instance.vmQueue.async {
          guard instance.vzVirtualMachine.canStop else {
            continuation.resume()
            return
          }
          instance.vzVirtualMachine.stop { error in
            if let error {
              continuation.resume(throwing: error)
            } else {
              continuation.resume()
            }
          }
        }
      }
    }
  }
#endif
