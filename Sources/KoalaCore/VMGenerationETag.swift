import CryptoKit
import Foundation

/// The entity tag of a VM's spec generation, shared by inspect, spec
/// replacement, lifecycle preconditions and runtime updates.
public enum VMGenerationETag {
    public static func value(vmID: String, generation: Int64) -> String {
        var input = Data("koala.runtime-generation.v1".utf8)
        input.append(0)
        input.append(contentsOf: vmID.utf8)
        input.append(0)
        input.append(contentsOf: String(generation).utf8)
        let encoded = Data(SHA256.hash(data: input)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\"k1.\(encoded)\""
    }
}
