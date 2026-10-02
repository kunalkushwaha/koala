#if os(macOS)
  import Darwin
  import Foundation

  public struct F07ProcessIdentity: Sendable {
    public let pid: Int32
    public let parentPID: Int32
    public let path: String
  }

  public enum F07MetricsError: Error, CustomStringConvertible {
    case command(String)

    public var description: String {
      switch self { case .command(let message): message }
    }
  }

  public enum F07ProcessMetrics {
    public static func inventory() throws -> [F07ProcessIdentity] {
      let process = Process()
      let output = Pipe()
      let errors = Pipe()
      process.executableURL = URL(fileURLWithPath: "/bin/ps")
      process.arguments = ["-axo", "pid=,ppid=,comm="]
      process.standardOutput = output
      process.standardError = errors
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw F07MetricsError.command(
          String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
      }
      return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
        let parts = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else {
          return nil
        }
        return F07ProcessIdentity(pid: pid, parentPID: ppid, path: String(parts[2]))
      }
    }

    public static func sample(
      helperPIDs: Set<Int32>, baselinePIDs: Set<Int32>, phase: String
    ) throws -> F07Snapshot {
      let current = try inventory()
      var metrics: [F07ProcessMetric] = []
      for identity in current {
        let role: String
        if helperPIDs.contains(identity.pid) {
          role = "network-helper"
        } else if !baselinePIDs.contains(identity.pid) {
          let lower = identity.path.lowercased()
          guard lower.contains("virtualization") || lower.contains("virtualmachine") else {
            continue
          }
          role = "apple-virtualization-framework"
        } else {
          continue
        }
        if let value = sample(identity, role: role) { metrics.append(value) }
      }
      return F07Snapshot(phase: phase, processes: metrics)
    }

    public static func alive(_ pids: [Int32]) -> Bool {
      pids.contains { Darwin.kill($0, 0) == 0 || errno == EPERM }
    }

    private static func sample(_ identity: F07ProcessIdentity, role: String)
      -> F07ProcessMetric?
    {
      var usage = rusage_info_v4()
      let result = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
          proc_pid_rusage(identity.pid, RUSAGE_INFO_V4, $0)
        }
      }
      guard result == 0 else { return nil }
      let regions = residentRegions(pid: identity.pid)
      return F07ProcessMetric(
        pid: identity.pid, role: role, path: identity.path,
        physicalFootprintBytes: usage.ri_phys_footprint,
        residentBytes: usage.ri_resident_size,
        privateResidentBytes: regions?.privateBytes,
        sharedResidentBytes: regions?.sharedBytes,
        userCPUTimeNanoseconds: usage.ri_user_time,
        systemCPUTimeNanoseconds: usage.ri_system_time
      )
    }

    private static func residentRegions(pid: Int32)
      -> (privateBytes: UInt64, sharedBytes: UInt64)?
    {
      var address: UInt64 = 0
      var privatePages: UInt64 = 0
      var sharedPages: UInt64 = 0
      var found = false
      while true {
        var info = proc_regionwithpathinfo()
        let expected = MemoryLayout<proc_regionwithpathinfo>.size
        let read = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &info, Int32(expected))
        guard read == expected else { break }
        found = true
        privatePages += UInt64(info.prp_prinfo.pri_private_pages_resident)
        sharedPages += UInt64(info.prp_prinfo.pri_shared_pages_resident)
        let next = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
        guard next > address else { break }
        address = next
      }
      guard found else { return nil }
      let pageSize = UInt64(getpagesize())
      return (privatePages * pageSize, sharedPages * pageSize)
    }
  }
#endif
