import Foundation
import KoalaSystem

public enum ImageError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidReference
    case unsupportedArchitecture
    case unsupportedMediaType(String)
    case invalidDescriptor
    case responseTooLarge
    case imageTooLarge
    case tooManyLayers
    case digestMismatch(expected: String, actual: String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case unauthorized
    case invalidChallenge
    case insecureRedirect
    case httpStatus(Int)
    case credentialUploadNotFound
    case credentialUploadExpired
    case credentialUploadConsumed
    case credentialOwnerMismatch
    case credentialTooLarge
    case contentUnavailable(String)
    case filesystem(String)
    case extractionRejected(String)
    case expansionLimit
    case diffIDMismatch(expected: String, actual: String)
    case preparationTimeout
    /// S04A2B1: the extractor ended without a decided outcome (a signal, an
    /// unexpected exit status, no result) or failed on its own side.
    case extractorFailed(String)
    /// L01B2: something this host cannot do yet (registry access on Linux).
    case unsupportedCapability(String)

    public var description: String {
        switch self {
        case .invalidReference: "invalid OCI reference"
        case .unsupportedArchitecture: "OCI image has no \(HostPlatform.guest) manifest"
        case .unsupportedMediaType(let value): "unsupported OCI media type: \(value)"
        case .invalidDescriptor: "invalid OCI descriptor"
        case .responseTooLarge: "registry response exceeds its byte limit"
        case .imageTooLarge: "OCI image exceeds its compressed-byte limit"
        case .tooManyLayers: "OCI image has too many layers"
        case .digestMismatch: "registry content digest mismatch"
        case .sizeMismatch: "registry content size mismatch"
        case .unauthorized: "registry authorization failed"
        case .invalidChallenge: "registry authentication challenge is invalid"
        case .insecureRedirect: "registry redirect would weaken transport security"
        case .httpStatus(let value): "registry returned HTTP \(value)"
        case .credentialUploadNotFound: "credential upload not found"
        case .credentialUploadExpired: "credential upload expired"
        case .credentialUploadConsumed: "credential upload was already consumed"
        case .credentialOwnerMismatch: "credential upload owner mismatch"
        case .credentialTooLarge: "credential payload must contain 1 to 65536 bytes"
        case .contentUnavailable(let digest): "verified content is unavailable: \(digest)"
        case .filesystem(let operation): "image content-store failure: \(operation)"
        case .extractionRejected(let reason): "OCI extraction rejected: \(reason)"
        case .expansionLimit: "OCI expanded content exceeds its preparation limit"
        case .diffIDMismatch: "OCI layer DiffID mismatch"
        case .preparationTimeout: "OCI image preparation exceeded its time limit"
        case .extractorFailed(let how): "the image helper failed: \(how)"
        case .unsupportedCapability(let what): "\(what) is not supported on this host yet"
        }
    }
}

public struct OCIReference: Codable, Equatable, Hashable, Sendable {
    public let registry: String
    public let repository: String
    public let selector: String
    public let isDigest: Bool

    public var normalized: String {
        "\(registry)/\(repository)\(isDigest ? "@" : ":")\(selector)"
    }

    public var manifestPath: String {
        "/v2/\(repository)/manifests/\(selector)"
    }

    public static func parse(_ raw: String) throws -> OCIReference {
        guard !raw.isEmpty, !raw.contains("://"), !raw.contains("?"),
              !raw.contains("#"), !raw.contains("\\"), !raw.contains("..") else {
            throw ImageError.invalidReference
        }
        let digestParts = raw.split(separator: "@", omittingEmptySubsequences: false)
        guard digestParts.count <= 2 else { throw ImageError.invalidReference }
        var name = String(digestParts[0])
        var selector = "latest"
        var isDigest = false
        var tag: String?
        if let slash = name.lastIndex(of: "/"),
           let colon = name.lastIndex(of: ":"), colon > slash {
            tag = String(name[name.index(after: colon)...])
            name = String(name[..<colon])
        } else if !name.contains("/"), let colon = name.lastIndex(of: ":") {
            // A single-component name may contain a tag but cannot be a host:port.
            tag = String(name[name.index(after: colon)...])
            name = String(name[..<colon])
        }
        if let tag {
            guard !tag.isEmpty else { throw ImageError.invalidReference }
            selector = tag
        }
        if digestParts.count == 2 {
            // C56 (#432): `name:tag@digest`, as `docker images --digests` prints
            // it: the digest decides what is pulled, as in Docker; the tag is
            // dropped.
            selector = String(digestParts[1])
            isDigest = true
            guard validDigest(selector) else { throw ImageError.invalidReference }
        }
        guard !selector.isEmpty else { throw ImageError.invalidReference }
        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty }) else {
            throw ImageError.invalidReference
        }
        let first = String(components[0]).lowercased()
        let explicitRegistry = components.count > 1
            && (first.contains(".") || first.contains(":") || first == "localhost")
        let registry: String
        var repositoryParts: [Substring]
        if explicitRegistry {
            registry = first == "docker.io" ? "registry-1.docker.io" : first
            repositoryParts = Array(components.dropFirst())
        } else {
            registry = "registry-1.docker.io"
            repositoryParts = components
        }
        if repositoryParts.count == 1 { repositoryParts.insert("library", at: 0) }
        let repository = repositoryParts.map(String.init).joined(separator: "/").lowercased()
        guard validRegistry(registry), validRepository(repository) else {
            throw ImageError.invalidReference
        }
        return OCIReference(
            registry: registry, repository: repository, selector: selector,
            isDigest: isDigest)
    }

    public static func validDigest(_ value: String) -> Bool {
        guard value.hasPrefix("sha256:"), value.count == 71 else { return false }
        return value.dropFirst(7).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private static func validRegistry(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x7a).contains($0)
                || [0x2d, 0x2e, 0x3a, 0x5b, 0x5d].contains($0)
        }
    }

    private static func validRepository(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x7a).contains($0)
                || [0x2d, 0x2e, 0x2f, 0x5f].contains($0)
        }
    }
}

public struct OCIPlatform: Codable, Equatable, Sendable {
    public let os: String
    public let architecture: String
    public let variant: String?

    public init(os: String, architecture: String, variant: String? = nil) {
        self.os = os
        self.architecture = architecture
        self.variant = variant
    }

    /// L06G1: a guest native to this host (HostPlatform).
    public var isSupported: Bool {
        os == "linux" && architecture == HostPlatform.guestArchitecture && HostPlatform.guestVariants.contains(variant)
    }
}

public struct OCIDescriptor: Codable, Equatable, Sendable {
    public let mediaType: String
    public let digest: String
    public let size: Int64
    public let platform: OCIPlatform?

    public init(mediaType: String, digest: String, size: Int64, platform: OCIPlatform? = nil) {
        self.mediaType = mediaType
        self.digest = digest
        self.size = size
        self.platform = platform
    }
}

struct OCIIndex: Decodable {
    let schemaVersion: Int
    let mediaType: String?
    let manifests: [OCIDescriptor]
}

struct OCIManifest: Decodable {
    let schemaVersion: Int
    let mediaType: String?
    let config: OCIDescriptor
    let layers: [OCIDescriptor]
}

public struct ResolvedImage: Codable, Equatable, Sendable {
    public let reference: String
    public let manifestDigest: String
    public let configDigest: String
    public let layerDigests: [String]
    public let platform: String
    public let compressedBytes: Int64
    public let prepared: PreparedImageInfo?

    public init(
        reference: String, manifestDigest: String, configDigest: String,
        layerDigests: [String], platform: String = HostPlatform.guest,
        compressedBytes: Int64, prepared: PreparedImageInfo? = nil
    ) {
        self.reference = reference
        self.manifestDigest = manifestDigest
        self.configDigest = configDigest
        self.layerDigests = layerDigests
        self.platform = platform
        self.compressedBytes = compressedBytes
        self.prepared = prepared
    }
}

public struct PreparedImageInfo: Codable, Equatable, Sendable {
    public let cacheKey: String
    public let artifactDigest: String
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
    public let builderVersion: String
    public let formatVersion: String

    public init(
        cacheKey: String, artifactDigest: String, logicalBytes: Int64,
        allocatedBytes: Int64, builderVersion: String, formatVersion: String
    ) {
        self.cacheKey = cacheKey; self.artifactDigest = artifactDigest
        self.logicalBytes = logicalBytes; self.allocatedBytes = allocatedBytes
        self.builderVersion = builderVersion; self.formatVersion = formatVersion
    }
}

public enum OCIMediaType {
    public static let index = "application/vnd.oci.image.index.v1+json"
    public static let dockerIndex = "application/vnd.docker.distribution.manifest.list.v2+json"
    public static let manifest = "application/vnd.oci.image.manifest.v1+json"
    public static let dockerManifest = "application/vnd.docker.distribution.manifest.v2+json"
    public static let config = "application/vnd.oci.image.config.v1+json"
    public static let dockerConfig = "application/vnd.docker.container.image.v1+json"
    public static let layerPrefixes = [
        "application/vnd.oci.image.layer.v1", "application/vnd.docker.image.rootfs.diff.tar",
    ]
}
