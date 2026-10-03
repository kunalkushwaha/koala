import Foundation
import KoalaConfiguration
import KoalaImage

public struct ImageProcessMetadata: Equatable, Sendable {
    public let process: OCIProcessConfiguration
    public let users: GuestPasswdDatabase?

    public init(
        process: OCIProcessConfiguration,
        users: GuestPasswdDatabase? = nil
    ) {
        self.process = process; self.users = users
    }
}

public protocol ImageProcessMetadataProviding: Sendable {
    func metadata(for spec: KoalaVMSpec) async throws -> ImageProcessMetadata
}

public struct FixedImageProcessMetadataProvider: ImageProcessMetadataProviding {
    public let value: ImageProcessMetadata
    public init(_ value: ImageProcessMetadata) { self.value = value }
    public func metadata(for spec: KoalaVMSpec) async throws -> ImageProcessMetadata {
        value
    }
}

public struct ContentStoreImageProcessMetadataProvider: ImageProcessMetadataProviding {
    private let content: ContentStore
    public init(content: ContentStore) { self.content = content }

    public func metadata(for spec: KoalaVMSpec) async throws -> ImageProcessMetadata {
        guard spec.image.kind == .oci else {
            return ImageProcessMetadata(process: OCIProcessConfiguration())
        }
        let reference = try OCIReference.parse(spec.image.reference)
        let image = try await content.resolveOffline(reference)
        let document = try JSONDecoder().decode(
            OCIImageConfiguration.self,
            from: try await content.configurationData(for: image))
        let config = document.config
        return ImageProcessMetadata(process: OCIProcessConfiguration(
            entrypoint: config?.Entrypoint, arguments: config?.Cmd,
            environment: config?.Env ?? [], workingDirectory: config?.WorkingDir,
            user: config?.User))
    }
}

private struct OCIImageConfiguration: Decodable {
    struct Process: Decodable {
        let Entrypoint: [String]?
        let Cmd: [String]?
        let Env: [String]?
        let WorkingDir: String?
        let User: String?
    }
    let config: Process?
}
