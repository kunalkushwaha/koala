import Foundation
import KoalaConfiguration
import KoalaCore

/// Dispatches artifact resolution on the spec's image kind: OCI images to the
/// OCI resolver (lean), catalog images to the catalog resolver (full). A kind
/// with no configured resolver is incompatible (C11).
public struct CompositeArtifactResolver: ProductionJobArtifactResolving {
    private let oci: OCIProductionJobArtifactResolver?
    private let catalog: CatalogProductionJobArtifactResolver?

    public init(oci: OCIProductionJobArtifactResolver?, catalog: CatalogProductionJobArtifactResolver?) {
        self.oci = oci; self.catalog = catalog
    }

    public func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        let spec = try ConfigurationParser.validateVMSpec(Data(intent.canonicalSpecJSON.utf8)).spec
        switch spec.image.kind {
        case .oci:
            guard let oci else { throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE") }
            return try await oci.resolve(intent)
        case .catalog:
            guard let catalog else { throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE") }
            return try await catalog.resolve(intent)
        }
    }
}
