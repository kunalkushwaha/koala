#if os(macOS)
import Darwin
import Foundation

struct ProcessIdentity {
  let pid: Int32
  let path: String
}

struct ProcessMetric: Codable {
  let pid: Int32
  let path: String
  let physicalFootprintBytes: UInt64
}

struct Sample: Codable {
  let monotonicNanoseconds: UInt64
  let worker: [ProcessMetric]
  let networkHelper: [ProcessMetric]
  let virtualizationFramework: [ProcessMetric]
  let totalPhysicalFootprintBytes: UInt64
}

struct Report: Codable {
  let schemaVersion: Int
  let sampleIntervalMilliseconds: Int
  let samplesWithAllRoles: Int
  let maximumSimultaneousPhysicalFootprintBytes: UInt64
  let maximumByRoleBytes: [String: UInt64]
  let peak: Sample?
}

func inventory() throws -> [ProcessIdentity] {
  let process = Process()
  let output = Pipe()
  process.executableURL = URL(fileURLWithPath: "/bin/ps")
  process.arguments = ["-axo", "pid=,comm="]
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  try process.run()
  let data = output.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw NSError(domain: "F11", code: 1) }
  return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
    let fields = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
    guard fields.count == 2, let pid = Int32(fields[0]) else { return nil }
    return ProcessIdentity(pid: pid, path: String(fields[1]))
  }
}

func metric(_ identity: ProcessIdentity) -> ProcessMetric? {
  var usage = rusage_info_v4()
  let result = withUnsafeMutablePointer(to: &usage) { pointer in
    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
      proc_pid_rusage(identity.pid, RUSAGE_INFO_V4, $0)
    }
  }
  guard result == 0 else { return nil }
  return ProcessMetric(
    pid: identity.pid, path: identity.path,
    physicalFootprintBytes: usage.ri_phys_footprint)
}

guard CommandLine.arguments.count == 3 else {
  FileHandle.standardError.write(Data("usage: process-sampler OUTPUT DONE_FILE\n".utf8))
  exit(2)
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let done = CommandLine.arguments[2]
let baselineFramework = Set(try inventory().filter {
  $0.path.lowercased().contains("com.apple.virtualization.virtualmachine")
}.map(\.pid))
var samplesWithAllRoles = 0
var maximum: UInt64 = 0
var maximumByRole = ["worker": UInt64(0), "networkHelper": UInt64(0),
                     "virtualizationFramework": UInt64(0)]
var peak: Sample?

while !FileManager.default.fileExists(atPath: done) {
  let current = try inventory()
  let workers = current.filter { $0.path.contains("KoalaF09WorkerSeatbelt") }.compactMap(metric)
  let helpers = current.filter { $0.path.contains("KoalaNetF09") }.compactMap(metric)
  let frameworks = current.filter {
    !baselineFramework.contains($0.pid)
      && $0.path.lowercased().contains("com.apple.virtualization.virtualmachine")
  }.compactMap(metric)
  if !workers.isEmpty && !helpers.isEmpty && !frameworks.isEmpty {
    samplesWithAllRoles += 1
    let workerBytes = workers.reduce(0) { $0 + $1.physicalFootprintBytes }
    let helperBytes = helpers.reduce(0) { $0 + $1.physicalFootprintBytes }
    let frameworkBytes = frameworks.reduce(0) { $0 + $1.physicalFootprintBytes }
    maximumByRole["worker"] = max(maximumByRole["worker"]!, workerBytes)
    maximumByRole["networkHelper"] = max(maximumByRole["networkHelper"]!, helperBytes)
    maximumByRole["virtualizationFramework"] = max(
      maximumByRole["virtualizationFramework"]!, frameworkBytes)
    let sample = Sample(
      monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
      worker: workers, networkHelper: helpers, virtualizationFramework: frameworks,
      totalPhysicalFootprintBytes: workerBytes + helperBytes + frameworkBytes)
    if sample.totalPhysicalFootprintBytes > maximum {
      maximum = sample.totalPhysicalFootprintBytes
      peak = sample
    }
  }
  usleep(20_000)
}

let report = Report(
  schemaVersion: 1, sampleIntervalMilliseconds: 20,
  samplesWithAllRoles: samplesWithAllRoles,
  maximumSimultaneousPhysicalFootprintBytes: maximum,
  maximumByRoleBytes: maximumByRole, peak: peak)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
try encoder.encode(report).write(to: output, options: .atomic)
#else
fatalError("F11 process sampling requires macOS")
#endif
