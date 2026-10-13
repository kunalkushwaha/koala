import Foundation
import KoalaConfiguration
import KoalaImage

public struct ImageProcessMetadata: Equatable, Sendable {
    public let process: OCIProcessConfiguration
    public let users: GuestPasswdDatabase?
    public let groups: GuestGroupDatabase?

    public init(
        process: OCIProcessConfiguration,
        users: GuestPasswdDatabase? = nil, groups: GuestGroupDatabase? = nil
    ) {
        self.process = process; self.users = users; self.groups = groups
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
    private let preparer: (any ImagePreparer)?

    /// W10A: with a preparer, named users resolve from the prepared image's
    /// `/etc/passwd` and `/etc/group`.
    public init(content: ContentStore, preparer: (any ImagePreparer)? = nil) {
        self.content = content; self.preparer = preparer
    }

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
        let files = await preparer?.users(for: image)
        return ImageProcessMetadata(
            process: OCIProcessConfiguration(
                entrypoint: config?.Entrypoint, arguments: config?.Cmd,
                environment: config?.Env ?? [], workingDirectory: config?.WorkingDir,
                user: config?.User),
            users: files?.passwd.flatMap { try? GuestPasswdDatabase(data: Data($0.utf8)) },
            groups: files?.group.flatMap { try? GuestGroupDatabase(data: Data($0.utf8)) })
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
