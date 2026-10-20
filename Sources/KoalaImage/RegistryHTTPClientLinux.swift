#if !canImport(Darwin)
import Foundation
import KoalaAPI
import KoalaCore

/// L01B2: Linux has no registry transport yet, so this client makes no
/// request. Linux URLSession cannot pin a certificate (it never raises the
/// server-trust challenge) or enforce a byte limit while a body arrives (no
/// `bytes(for:)`); the AsyncHTTPClient transport is L06. Every network call
/// refuses, pinned or not.
public final class RegistryHTTPClient: @unchecked Sendable {
    public init(pinnedLeafSHA256: String? = nil) {}

    public func fetchManifest(
        reference: OCIReference, selector: String, credential: RegistryCredential?,
        maximumBytes: Int
    ) async throws -> RegistryResponse {
        throw ImageError.unsupportedCapability("registry access")
    }

    public func fetchBlob(
        reference: OCIReference, descriptor: OCIDescriptor,
        credential: RegistryCredential?, to output: URL, maximumBytes: Int64
    ) async throws {
        throw ImageError.unsupportedCapability("registry access")
    }
}
#endif
