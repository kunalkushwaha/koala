import Foundation
import Testing

@testable import KoalaF03Core

@Test func randomTokenIs256BitsEncodedAsHex() throws {
  let token = try F03Crypto.randomToken()
  #expect(token.count == 64)
  #expect(token.allSatisfy { $0.isHexDigit && !$0.isUppercase })
}

@Test func authenticatedRoundTripValuesAreBoundToRun() {
  let token = String(repeating: "ab", count: 32)
  let runID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
  let request = F03Crypto.requestMAC(
    token: token,
    operation: "status",
    nonce: "nonce",
    runID: runID
  )
  #expect(
    F03Crypto.constantTimeEqual(
      request,
      F03Crypto.requestMAC(
        token: token,
        operation: "status",
        nonce: "nonce",
        runID: runID
      )
    )
  )
  #expect(
    !F03Crypto.constantTimeEqual(
      request,
      F03Crypto.requestMAC(
        token: token,
        operation: "stop",
        nonce: "nonce",
        runID: runID
      )
    )
  )
}

@Test func responseProofIncludesProcessAndHelperState() {
  let token = "token"
  let runID = UUID()
  let live = F03Crypto.responseProof(
    token: token,
    nonce: "n",
    runID: runID,
    phase: .ready,
    workerPID: 11,
    helperPID: 12,
    helperAlive: true
  )
  let dead = F03Crypto.responseProof(
    token: token,
    nonce: "n",
    runID: runID,
    phase: .ready,
    workerPID: 11,
    helperPID: 12,
    helperAlive: false
  )
  #expect(live != dead)
}

@Test func runStateRoundTrips() throws {
  let state = F03RunState(
    runID: UUID(),
    workerPID: 42,
    helperPID: 43,
    phase: .ready,
    socketPath: "/tmp/f03.sock",
    diskPath: "/tmp/f03.ext4"
  )
  let data = try F03Files.encoder.encode(state)
  let decoded = try F03Files.decoder.decode(F03RunState.self, from: data)
  #expect(decoded.runID == state.runID)
  #expect(decoded.workerPID == 42)
  #expect(decoded.helperPID == 43)
  #expect(decoded.phase == .ready)
}

@Test func changedRunIDChangesAuthentication() {
  let token = "token"
  let first = F03Crypto.requestMAC(
    token: token,
    operation: "status",
    nonce: "n",
    runID: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
  )
  let second = F03Crypto.requestMAC(
    token: token,
    operation: "status",
    nonce: "n",
    runID: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-ffffffffffff")!
  )
  #expect(first != second)
}
