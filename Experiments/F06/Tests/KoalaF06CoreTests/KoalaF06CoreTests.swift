import Foundation
import Testing
@testable import KoalaF06Core

@Test func policyEncodingUsesVersionedImmutableShape() throws {
  let policy = F06Policy(
    vmID: "vm", runID: "run", internet: false, prohibitedPrefixes: ["10.0.0.0/8"],
    grants: [F06Grant(protocol: "tcp", address: "127.0.0.1", port: 1234)],
    aliases: [F06Alias(name: "broker.koala.internal", guestAddress: "192.0.2.10", finalAddress: "127.0.0.1")]
  )
  let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
  #expect(object["schemaVersion"] as? Int == 2)  // koala-net accepts only contract v2 (S01A1, F06A)
  #expect(object["internet"] as? Bool == false)
  #expect(object["specGeneration"] as? Int == 1)
  #expect((object["grants"] as? [[String: Any]])?.count == 1)
}

@Test func probePassRequiresExpectedExitDirection() {
  #expect(F06Probe(name: "allow", expected: "success", exitCode: 0, stdout: "", stderr: "").passed)
  #expect(F06Probe(name: "deny", expected: "failure", exitCode: 1, stdout: "", stderr: "").passed)
  #expect(!F06Probe(name: "wrong", expected: "failure", exitCode: 0, stdout: "", stderr: "").passed)
}
