import Foundation
import KoalaSystem

public struct CatalogResources: Codable, Equatable, Sendable {
    public let vcpus: Int64
    public let memoryMiB: Int64
    public let diskMiB: Int64
    public let measured: Bool
    public let status: String

    public init(
        vcpus: Int64, memoryMiB: Int64, diskMiB: Int64,
        measured: Bool = true, status: String = "selected-default"
    ) {
        self.vcpus = vcpus; self.memoryMiB = memoryMiB; self.diskMiB = diskMiB
        self.measured = measured; self.status = status
    }
}

public struct CatalogProvenance: Codable, Equatable, Sendable {
    public let sourceReference: String
    public let packageLockSHA256: String

    public init(sourceReference: String, packageLockSHA256: String) {
        self.sourceReference = sourceReference
        self.packageLockSHA256 = packageLockSHA256
    }
}

public struct CatalogManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int64
    public let catalogId: String
    public let catalogVersion: Int64
    public let platform: String
    public let profile: RuntimeProfileFamily
    public let imageDigest: String
    public let runtimeFamily: String
    public let resources: CatalogResources
    public let provenance: CatalogProvenance
    public let signedPayloadDigest: String?

    public init(
        schemaVersion: Int64 = 1,
        catalogId: String, catalogVersion: Int64,
        platform: String = HostPlatform.guest, profile: RuntimeProfileFamily,
        imageDigest: String, runtimeFamily: String,
        resources: CatalogResources, provenance: CatalogProvenance,
        signedPayloadDigest: String? = nil
    ) {
        self.schemaVersion = schemaVersion; self.catalogId = catalogId
        self.catalogVersion = catalogVersion; self.platform = platform
        self.profile = profile; self.imageDigest = imageDigest
        self.runtimeFamily = runtimeFamily; self.resources = resources
        self.provenance = provenance; self.signedPayloadDigest = signedPayloadDigest
    }
}

public struct VerifiedCatalogEntry: Equatable, Sendable {
    public let digest: String
    public let manifest: CatalogManifest
    public let canonicalManifest: Data
    public let keyID: String
    public let directory: URL
    public let manifestIdentity: RuntimeFileIdentity
    public let signatureIdentity: RuntimeFileIdentity
}

public enum CatalogEntryError: Error, Equatable, Sendable, CustomStringConvertible {
    case notFound
    case untrusted
    case corrupt
    case resourceExhausted

    public var code: String {
        switch self {
        case .notFound: "CATALOG_NOT_FOUND"
        case .untrusted: "CATALOG_UNTRUSTED"
        case .corrupt: "CATALOG_CORRUPT"
        case .resourceExhausted: "RESOURCE_EXHAUSTED"
        }
    }

    public var description: String { code }
}

public struct CatalogEntryLimits: Equatable, Sendable {
    public let maximumManifestBytes: Int
    public let maximumSignatureBytes: Int

    public init(
        maximumManifestBytes: Int = 64 * 1_024,
        maximumSignatureBytes: Int = 16 * 1_024
    ) {
        self.maximumManifestBytes = maximumManifestBytes
        self.maximumSignatureBytes = maximumSignatureBytes
    }
}
