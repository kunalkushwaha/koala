import Foundation
import KoalaSystem

public enum RuntimeCompatibilityPolicy {
    public static func validate(
        current: VerifiedRuntimeBundle,
        candidate: VerifiedRuntimeBundle,
        capabilities: RuntimeHostCapabilities
    ) throws {
        let currentManifest = current.manifest
        let candidateManifest = candidate.manifest

        guard currentManifest.platform == HostPlatform.guest,
              candidateManifest.platform == HostPlatform.guest else {
            throw RuntimeBundleError.incompatible(.platform)
        }
        guard currentManifest.profileFamily == capabilities.profileFamily,
              candidateManifest.profileFamily == capabilities.profileFamily else {
            throw RuntimeBundleError.incompatible(.profile)
        }
        guard currentManifest.schemaVersion == 1,
              candidateManifest.schemaVersion == 1,
              currentManifest.deviceProfileMajor == HostPlatform.deviceProfileMajor,
              candidateManifest.deviceProfileMajor == currentManifest.deviceProfileMajor else {
            throw RuntimeBundleError.incompatible(.deviceProfile)
        }
        guard candidateManifest.koalaGuestProtocol.minimum <= capabilities.protocolVersion,
              capabilities.protocolVersion <= candidateManifest.koalaGuestProtocol.maximum else {
            throw RuntimeBundleError.incompatible(.protocolVersion)
        }

        let requiredOperations = Set(["prepare", "exec", "ping", "shutdown"])
        guard requiredOperations.isSubset(of: Set(candidateManifest.operations)) else {
            throw RuntimeBundleError.incompatible(.operations)
        }

        let requiredRoles: Set<String>
        switch capabilities.profileFamily {
        case .lean:
            requiredRoles = ["kernel", "init-filesystem", "base-filesystem"]
        case .full:
            requiredRoles = ["kernel", "root-filesystem", "package-lock"]
        }
        let roles = Set(candidateManifest.artifacts.map(\.role))
        guard requiredRoles.isSubset(of: roles),
              roles.subtracting(requiredRoles).isSubset(of: capabilities.additionalArtifactRoles)
        else {
            throw RuntimeBundleError.incompatible(.artifactRoles)
        }

        guard candidateManifest.filesystemBuilder == currentManifest.filesystemBuilder else {
            throw RuntimeBundleError.incompatible(.filesystemBuilder)
        }
        let currentAdapter = currentManifest.upstreamAdapter
        let candidateAdapter = candidateManifest.upstreamAdapter
        guard candidateAdapter.kind == currentAdapter.kind,
              candidateAdapter.service == currentAdapter.service,
              candidateAdapter.port == currentAdapter.port,
              candidateAdapter.commit == currentAdapter.commit else {
            throw RuntimeBundleError.incompatible(.upstreamAdapter)
        }
        guard candidateManifest.sandboxCompatibility
                == currentManifest.sandboxCompatibility else {
            throw RuntimeBundleError.incompatible(.sandbox)
        }
        let services = Set(candidateManifest.reservedHostServices ?? [])
        guard services.isSubset(of: capabilities.reservedHostServices) else {
            throw RuntimeBundleError.incompatible(.hostService)
        }
    }
}
