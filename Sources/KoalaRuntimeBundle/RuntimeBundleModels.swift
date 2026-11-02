import Foundation
import KoalaSystem

public enum RuntimeProfileFamily: String, Codable, CaseIterable, Sendable {
    case lean
    case full
}

public struct RuntimeProtocolVersion: Codable, Equatable, Comparable, Sendable {
    public let major: Int64
    public let minor: Int64

    public init(major: Int64, minor: Int64) {
        self.major = major
        self.minor = minor
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.major == rhs.major ? lhs.minor < rhs.minor : lhs.major < rhs.major
    }
}

public struct RuntimeGuestProtocol: Codable, Equatable, Sendable {
    public let minimum: RuntimeProtocolVersion
    public let maximum: RuntimeProtocolVersion
    public let transcriptSHA256: String

    public init(
        minimum: RuntimeProtocolVersion,
        maximum: RuntimeProtocolVersion,
        transcriptSHA256: String
    ) {
        self.minimum = minimum
        self.maximum = maximum
        self.transcriptSHA256 = transcriptSHA256
    }
}

public struct RuntimeUpstreamAdapter: Codable, Equatable, Sendable {
    public let kind: String
    public let service: String
    public let port: Int64
    public let commit: String
    public let artifactDigest: String
    public let evidenceSHA256: String

    public init(
        kind: String,
        service: String,
        port: Int64,
        commit: String,
        artifactDigest: String,
        evidenceSHA256: String
    ) {
        self.kind = kind
        self.service = service
        self.port = port
        self.commit = commit
        self.artifactDigest = artifactDigest
        self.evidenceSHA256 = evidenceSHA256
    }
}

public struct RuntimeArtifactDescriptor: Codable, Equatable, Hashable, Sendable {
    public let role: String
    public let sha256: String
    public let sizeBytes: Int64

    public init(role: String, sha256: String, sizeBytes: Int64) {
        self.role = role
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
    }
}

public struct RuntimeSandboxCompatibility: Codable, Equatable, Sendable {
    public let workerMechanism: String
    public let requiresProfileDigest: Bool

    public init(workerMechanism: String, requiresProfileDigest: Bool) {
        self.workerMechanism = workerMechanism
        self.requiresProfileDigest = requiresProfileDigest
    }
}

public struct RuntimeManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int64
    public let runtimeDigest: String
    public let platform: String
    public let profileFamily: RuntimeProfileFamily
    public let koalaGuestProtocol: RuntimeGuestProtocol
    public let upstreamAdapter: RuntimeUpstreamAdapter
    public let deviceProfileMajor: Int64
    public let artifacts: [RuntimeArtifactDescriptor]
    public let operations: [String]
    public let sandboxCompatibility: RuntimeSandboxCompatibility
    public let filesystemBuilder: String
    public let reservedHostServices: [String]?

    public init(
        schemaVersion: Int64 = 1,
        runtimeDigest: String,
        platform: String = HostPlatform.guest,
        profileFamily: RuntimeProfileFamily,
        koalaGuestProtocol: RuntimeGuestProtocol,
        upstreamAdapter: RuntimeUpstreamAdapter,
        deviceProfileMajor: Int64 = HostPlatform.deviceProfileMajor,
        artifacts: [RuntimeArtifactDescriptor],
        operations: [String],
        sandboxCompatibility: RuntimeSandboxCompatibility,
        filesystemBuilder: String,
        reservedHostServices: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.runtimeDigest = runtimeDigest
        self.platform = platform
        self.profileFamily = profileFamily
        self.koalaGuestProtocol = koalaGuestProtocol
        self.upstreamAdapter = upstreamAdapter
        self.deviceProfileMajor = deviceProfileMajor
        self.artifacts = artifacts
        self.operations = operations
        self.sandboxCompatibility = sandboxCompatibility
        self.filesystemBuilder = filesystemBuilder
        self.reservedHostServices = reservedHostServices
    }
}

public struct RuntimeFileIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let sizeBytes: Int64
    /// The inode change time where the host reuses inode numbers at once
    /// (Linux); nil on Darwin, whose identities are unchanged (L01A).
    public let changeNanoseconds: Int64?

    public init(device: UInt64, inode: UInt64, sizeBytes: Int64, changeNanoseconds: Int64? = nil) {
        self.device = device
        self.inode = inode
        self.sizeBytes = sizeBytes
        self.changeNanoseconds = changeNanoseconds
    }
}

/// C26 (#309): how an artifact's content was established in this verify.
public enum RuntimeArtifactVerification: String, Sendable {
    /// Its SHA-256 was computed now.
    case hashed
    /// An earlier hash of this same file (the same stamp) was reused.
    case remembered
}

public struct VerifiedRuntimeArtifact: Equatable, Sendable {
    public let descriptor: RuntimeArtifactDescriptor
    public let url: URL
    public let identity: RuntimeFileIdentity
    /// C26: not part of equality; the same file verified twice is the same
    /// artifact whether it was hashed or remembered.
    public let verification: RuntimeArtifactVerification

    init(
        descriptor: RuntimeArtifactDescriptor,
        url: URL,
        identity: RuntimeFileIdentity,
        verification: RuntimeArtifactVerification = .hashed
    ) {
        self.descriptor = descriptor
        self.url = url
        self.identity = identity
        self.verification = verification
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.descriptor == rhs.descriptor && lhs.url == rhs.url && lhs.identity == rhs.identity
    }
}

public struct VerifiedRuntimeBundle: Equatable, Sendable {
    public let manifest: RuntimeManifest
    public let canonicalManifest: Data
    public let keyID: String
    public let directory: URL
    public let manifestIdentity: RuntimeFileIdentity
    public let signatureIdentity: RuntimeFileIdentity
    public let artifacts: [VerifiedRuntimeArtifact]

    init(
        manifest: RuntimeManifest,
        canonicalManifest: Data,
        keyID: String,
        directory: URL,
        manifestIdentity: RuntimeFileIdentity,
        signatureIdentity: RuntimeFileIdentity,
        artifacts: [VerifiedRuntimeArtifact]
    ) {
        self.manifest = manifest
        self.canonicalManifest = canonicalManifest
        self.keyID = keyID
        self.directory = directory
        self.manifestIdentity = manifestIdentity
        self.signatureIdentity = signatureIdentity
        self.artifacts = artifacts
    }
}

public enum RuntimeCompatibilityFailure: String, Codable, Equatable, Sendable {
    case platform = "RUNTIME_INCOMPATIBLE_PLATFORM"
    case profile = "RUNTIME_INCOMPATIBLE_PROFILE"
    case deviceProfile = "RUNTIME_INCOMPATIBLE_DEVICE_PROFILE"
    case protocolVersion = "RUNTIME_INCOMPATIBLE_PROTOCOL"
    case operations = "RUNTIME_INCOMPATIBLE_OPERATIONS"
    case artifactRoles = "RUNTIME_INCOMPATIBLE_ARTIFACT_ROLES"
    case filesystemBuilder = "RUNTIME_INCOMPATIBLE_FILESYSTEM_BUILDER"
    case upstreamAdapter = "RUNTIME_INCOMPATIBLE_UPSTREAM_ADAPTER"
    case sandbox = "RUNTIME_INCOMPATIBLE_SANDBOX"
    case hostService = "RUNTIME_INCOMPATIBLE_HOST_SERVICE"
}

public enum RuntimeBundleError: Error, Equatable, Sendable, CustomStringConvertible {
    case notFound
    case untrusted
    case corrupt
    case incompatible(RuntimeCompatibilityFailure)
    case resourceExhausted

    public var code: String {
        switch self {
        case .notFound: "RUNTIME_NOT_FOUND"
        case .untrusted: "RUNTIME_UNTRUSTED"
        case .corrupt: "RUNTIME_CORRUPT"
        case .incompatible(let reason): reason.rawValue
        case .resourceExhausted: "RESOURCE_EXHAUSTED"
        }
    }

    public var description: String { code }
}

public struct RuntimeBundleLimits: Equatable, Sendable {
    public let maximumManifestBytes: Int
    public let maximumSignatureBytes: Int
    public let maximumArtifacts: Int
    public let maximumArtifactBytes: Int64
    public let maximumTotalArtifactBytes: Int64
    public let maximumBundleEntries: Int

    public init(
        maximumManifestBytes: Int = 1_048_576,
        maximumSignatureBytes: Int = 16_384,
        maximumArtifacts: Int = 64,
        maximumArtifactBytes: Int64 = 64 * 1_024 * 1_024 * 1_024,
        maximumTotalArtifactBytes: Int64 = 128 * 1_024 * 1_024 * 1_024,
        maximumBundleEntries: Int = 256
    ) {
        self.maximumManifestBytes = maximumManifestBytes
        self.maximumSignatureBytes = maximumSignatureBytes
        self.maximumArtifacts = maximumArtifacts
        self.maximumArtifactBytes = maximumArtifactBytes
        self.maximumTotalArtifactBytes = maximumTotalArtifactBytes
        self.maximumBundleEntries = maximumBundleEntries
    }
}

public struct RuntimeHostCapabilities: Equatable, Sendable {
    public let protocolVersion: RuntimeProtocolVersion
    public let profileFamily: RuntimeProfileFamily
    public let additionalArtifactRoles: Set<String>
    public let reservedHostServices: Set<String>

    public init(
        protocolVersion: RuntimeProtocolVersion = .init(major: 1, minor: 0),
        profileFamily: RuntimeProfileFamily,
        additionalArtifactRoles: Set<String> = [],
        reservedHostServices: Set<String> = []
    ) {
        self.protocolVersion = protocolVersion
        self.profileFamily = profileFamily
        self.additionalArtifactRoles = additionalArtifactRoles
        self.reservedHostServices = reservedHostServices
    }
}

public enum RuntimeAvailabilityStatus: String, Codable, Sendable {
    case compatible
    case rejected
}

public struct RuntimeAvailabilityEntry: Codable, Equatable, Sendable {
    public let digest: String
    public let status: RuntimeAvailabilityStatus
    public let rejectionCode: String?

    public init(
        digest: String,
        status: RuntimeAvailabilityStatus,
        rejectionCode: String? = nil
    ) {
        self.digest = digest
        self.status = status
        self.rejectionCode = rejectionCode
    }
}
