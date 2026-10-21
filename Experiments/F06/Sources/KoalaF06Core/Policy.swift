import Foundation

public struct F06Grant: Codable, Sendable {
  public let kind: String
  public let `protocol`: String
  public let address: String
  public let port: UInt16

  public init(kind: String = "host-service", protocol: String, address: String, port: UInt16) {
    self.kind = kind
    self.protocol = `protocol`
    self.address = address
    self.port = port
  }
}

public struct F06Alias: Codable, Sendable {
  public let name: String
  public let guestAddress: String
  public let finalAddress: String

  public init(name: String, guestAddress: String, finalAddress: String) {
    self.name = name
    self.guestAddress = guestAddress
    self.finalAddress = finalAddress
  }
}

public struct F06Policy: Codable, Sendable {
  public let schemaVersion: Int
  public let vmID: String
  public let runID: String
  public let specGeneration: UInt64
  public let routeRevision: UInt64
  public let internet: Bool
  public let guestAddress: String
  public let guestMAC: String
  public let gatewayAddress: String
  public let gatewayMAC: String
  public let prohibitedPrefixes: [String]
  public let grants: [F06Grant]
  public let aliases: [F06Alias]
  public let maxActiveFlows: Int
  public let maxDNSAnswers: Int

  public init(
    vmID: String, runID: String, internet: Bool, prohibitedPrefixes: [String],
    grants: [F06Grant], aliases: [F06Alias], routeRevision: UInt64 = 1,
    maxActiveFlows: Int = 64, maxDNSAnswers: Int = 8
  ) {
    self.schemaVersion = 2  // network contract v2 (S01A1); F06A, issue #38
    self.vmID = vmID
    self.runID = runID
    self.specGeneration = 1
    self.routeRevision = routeRevision
    self.internet = internet
    self.guestAddress = "192.168.127.2"
    self.guestMAC = "5a:94:ef:e4:0c:ee"
    self.gatewayAddress = "192.168.127.1"
    self.gatewayMAC = "5a:94:ef:e4:0c:dd"
    self.prohibitedPrefixes = prohibitedPrefixes
    self.grants = grants
    self.aliases = aliases
    self.maxActiveFlows = maxActiveFlows
    self.maxDNSAnswers = maxDNSAnswers
  }
}

public struct F06Probe: Codable, Sendable {
  public let name: String
  public let expected: String
  public let exitCode: Int32
  public let stdout: String
  public let stderr: String

  public init(name: String, expected: String, exitCode: Int32, stdout: String, stderr: String) {
    self.name = name
    self.expected = expected
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }

  public var passed: Bool {
    switch expected {
    case "success": exitCode == 0
    case "failure": exitCode != 0
    default: false
    }
  }
}

public struct F06RunReport: Codable, Sendable {
  public let internet: Bool
  public let vmID: String
  public let runID: String
  public let helperPID: Int32
  public let packetAttachment: String
  public let alternateAttachmentCount: Int
  public let probes: [F06Probe]
  public let vmResponsiveAfterHelperKill: Bool
  public let routeSuspensionClosedFlow: Bool
  public let helperKilled: Bool
  public let eventsFile: String
  public let bootLog: String

  public init(
    internet: Bool, vmID: String, runID: String, helperPID: Int32,
    packetAttachment: String, alternateAttachmentCount: Int, probes: [F06Probe],
    vmResponsiveAfterHelperKill: Bool, routeSuspensionClosedFlow: Bool,
    helperKilled: Bool, eventsFile: String, bootLog: String
  ) {
    self.internet = internet
    self.vmID = vmID
    self.runID = runID
    self.helperPID = helperPID
    self.packetAttachment = packetAttachment
    self.alternateAttachmentCount = alternateAttachmentCount
    self.probes = probes
    self.vmResponsiveAfterHelperKill = vmResponsiveAfterHelperKill
    self.routeSuspensionClosedFlow = routeSuspensionClosedFlow
    self.helperKilled = helperKilled
    self.eventsFile = eventsFile
    self.bootLog = bootLog
  }
}

public struct F06Report: Codable, Sendable {
  public let schemaVersion: Int
  public let generatedAt: Date
  public let osVersion: String
  public let machine: String
  public let routeSnapshot: String
  public let runs: [F06RunReport]
  public let policyUnitSuite: String
  public let peerGrantRejected: Bool
  public let mappedAddressCanonicalized: Bool
  public let noGuestAdminAPI: Bool

  public init(
    schemaVersion: Int, generatedAt: Date, osVersion: String, machine: String,
    routeSnapshot: String, runs: [F06RunReport], policyUnitSuite: String,
    peerGrantRejected: Bool, mappedAddressCanonicalized: Bool, noGuestAdminAPI: Bool
  ) {
    self.schemaVersion = schemaVersion
    self.generatedAt = generatedAt
    self.osVersion = osVersion
    self.machine = machine
    self.routeSnapshot = routeSnapshot
    self.runs = runs
    self.policyUnitSuite = policyUnitSuite
    self.peerGrantRejected = peerGrantRejected
    self.mappedAddressCanonicalized = mappedAddressCanonicalized
    self.noGuestAdminAPI = noGuestAdminAPI
  }
}
