import CryptoKit
import Foundation

public enum F03Crypto {
  public static func randomToken() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == 0 else {
      throw F03Error.io("secure random token generation failed with status \(status)")
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func requestMAC(
    token: String,
    operation: String,
    nonce: String,
    runID: UUID
  ) -> String {
    hmac(token: token, message: "request|\(operation)|\(nonce)|\(runID.uuidString)")
  }

  public static func responseProof(
    token: String,
    nonce: String,
    runID: UUID,
    phase: F03RunPhase,
    workerPID: Int32,
    helperPID: Int32,
    helperAlive: Bool
  ) -> String {
    hmac(
      token: token,
      message:
        "response|\(nonce)|\(runID.uuidString)|\(phase.rawValue)|\(workerPID)|\(helperPID)|\(helperAlive)"
    )
  }

  public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
    let left = Array(lhs.utf8)
    let right = Array(rhs.utf8)
    guard left.count == right.count else { return false }
    var difference: UInt8 = 0
    for index in left.indices {
      difference |= left[index] ^ right[index]
    }
    return difference == 0
  }

  private static func hmac(token: String, message: String) -> String {
    let key = SymmetricKey(data: Data(token.utf8))
    let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
    return code.map { String(format: "%02x", $0) }.joined()
  }
}
