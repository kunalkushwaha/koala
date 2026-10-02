import Darwin
import Foundation

public enum F03Control {
  public static func request(
    operation: String,
    state: F03RunState,
    token: String
  ) throws -> F03ControlResponse {
    let nonce = UUID().uuidString.lowercased()
    let request = F03ControlRequest(
      operation: operation,
      runID: state.runID,
      nonce: nonce,
      authentication: F03Crypto.requestMAC(
        token: token,
        operation: operation,
        nonce: nonce,
        runID: state.runID
      )
    )
    let payload = try F03Files.encoder.encode(request)
    let responseData = try F03UnixSocket.request(path: state.socketPath, payload: payload)
    let response = try F03Files.decoder.decode(F03ControlResponse.self, from: responseData)
    guard response.runID == state.runID, response.nonce == nonce else {
      throw F03Error.authentication("worker returned a mismatched identity or nonce")
    }
    let expected = F03Crypto.responseProof(
      token: token,
      nonce: nonce,
      runID: response.runID,
      phase: response.phase,
      workerPID: response.workerPID,
      helperPID: response.helperPID,
      helperAlive: response.helperAlive
    )
    guard F03Crypto.constantTimeEqual(response.proof, expected) else {
      throw F03Error.authentication("worker response proof is invalid")
    }
    return response
  }

  public static func serve(
    state: F03RunState,
    token: String,
    helperAlive: @escaping @Sendable () -> Bool
  ) throws {
    try F03UnixSocket.serve(path: state.socketPath) { payload in
      let request = try F03Files.decoder.decode(F03ControlRequest.self, from: payload)
      guard request.runID == state.runID else {
        throw F03Error.authentication("request run UUID does not match worker")
      }
      let expected = F03Crypto.requestMAC(
        token: token,
        operation: request.operation,
        nonce: request.nonce,
        runID: request.runID
      )
      guard F03Crypto.constantTimeEqual(request.authentication, expected) else {
        throw F03Error.authentication("request authentication failed")
      }
      guard request.operation == "status" || request.operation == "stop" else {
        throw F03Error.invalid("unsupported operation \(request.operation)")
      }
      let alive = helperAlive()
      let response = F03ControlResponse(
        schemaVersion: 1,
        runID: state.runID,
        nonce: request.nonce,
        phase: state.phase,
        workerPID: state.workerPID,
        helperPID: state.helperPID,
        helperAlive: alive,
        proof: F03Crypto.responseProof(
          token: token,
          nonce: request.nonce,
          runID: state.runID,
          phase: state.phase,
          workerPID: state.workerPID,
          helperPID: state.helperPID,
          helperAlive: alive
        )
      )
      return (try F03Files.encoder.encode(response), request.operation == "stop")
    }
  }

  public static func processAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
  }
}
