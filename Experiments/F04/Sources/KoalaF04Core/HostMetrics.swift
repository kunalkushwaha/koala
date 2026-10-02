#if os(macOS)
  import Darwin
  import Foundation

  public struct F04ProcessIdentity: Sendable {
    public let pid: Int32
    public let parentPID: Int32
    public let path: String
  }

  public enum F04HostMetricsError: Error, CustomStringConvertible {
    case command(String)
    case parse(String)

    public var description: String {
      switch self {
      case .command(let message), .parse(let message): message
      }
    }
  }

  public enum F04HostMetrics {
    public static func processInventory() throws -> [F04ProcessIdentity] {
      let output = try command("/bin/ps", ["-axo", "pid=,ppid=,comm="])
      return output.split(separator: "\n").compactMap { line in
        let parts = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else {
          return nil
        }
        return F04ProcessIdentity(pid: pid, parentPID: ppid, path: String(parts[2]))
      }
    }

    public static func attributableProcesses(
      baselinePIDs: Set<Int32>,
      current: [F04ProcessIdentity],
      workerPID: Int32 = getpid()
    ) -> [F04ProcessMemory] {
      let selected = current.filter { identity in
        if identity.pid == workerPID { return true }
        guard !baselinePIDs.contains(identity.pid) else { return false }
        let path = identity.path.lowercased()
        return path.contains("virtualization") || path.contains("virtualmachine")
      }
      return F04Attribution.unique(
        selected.compactMap { identity in
          sampleProcess(identity, workerPID: workerPID)
        })
    }

    public static func hostMemory() throws -> F04HostMemory {
      let output = try command("/usr/bin/vm_stat", [])
      let lines = output.split(separator: "\n").map(String.init)
      guard let first = lines.first,
        let pageSizeText = first.split(separator: " ").first(where: { UInt64($0) != nil }),
        let pageSize = UInt64(pageSizeText)
      else {
        throw F04HostMetricsError.parse("cannot parse vm_stat page size")
      }
      var values: [String: UInt64] = [:]
      for line in lines.dropFirst() {
        let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { continue }
        let digits = parts[1].filter(\.isNumber)
        if let pages = UInt64(digits) { values[parts[0]] = pages * pageSize }
      }
      return F04HostMemory(
        pageSize: pageSize,
        freeBytes: values["Pages free"] ?? 0,
        activeBytes: values["Pages active"] ?? 0,
        inactiveBytes: values["Pages inactive"] ?? 0,
        wiredBytes: values["Pages wired down"] ?? 0,
        compressedBytes: values["Pages occupied by compressor"] ?? 0
      )
    }

    private static func sampleProcess(_ identity: F04ProcessIdentity, workerPID: Int32)
      -> F04ProcessMemory?
    {
      var usage = rusage_info_v4()
      let result = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
          proc_pid_rusage(identity.pid, RUSAGE_INFO_V4, $0)
        }
      }
      guard result == 0 else { return nil }
      let regions = residentRegions(pid: identity.pid)
      return F04ProcessMemory(
        pid: identity.pid,
        role: identity.pid == workerPID ? "worker" : "apple-virtualization-framework",
        path: identity.path,
        physFootprintBytes: usage.ri_phys_footprint,
        residentBytes: usage.ri_resident_size,
        privateResidentBytes: regions?.privateBytes,
        sharedResidentBytes: regions?.sharedBytes
      )
    }

    private static func residentRegions(pid: Int32) -> (privateBytes: UInt64, sharedBytes: UInt64)?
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

    private static func command(_ executable: String, _ arguments: [String]) throws -> String {
      let process = Process()
      let output = Pipe()
      let errors = Pipe()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.standardOutput = output
      process.standardError = errors
      try process.run()
      // Drain stdout while the child runs. A full `ps` inventory can exceed
      // the pipe capacity and would otherwise deadlock before waitUntilExit.
      let outputData = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let message = String(
          decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        throw F04HostMetricsError.command("\(executable) failed: \(message)")
      }
      return String(decoding: outputData, as: UTF8.self)
    }
  }
#endif
