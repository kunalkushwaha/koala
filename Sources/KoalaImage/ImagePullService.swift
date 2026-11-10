import Crypto
import Foundation
import KoalaAPI

public struct ImagePullLimits: Sendable {
    public let manifestBytes: Int
    /// S02A2B1: the config is read whole; real ones are kilobytes.
    public let configBytes: Int
    public let blobBytes: Int64
    public let imageBytes: Int64
    public let layerCount: Int

    public init(
        manifestBytes: Int = 4 * 1024 * 1024, configBytes: Int = 4 * 1024 * 1024,
        blobBytes: Int64 = 8 * 1024 * 1024 * 1024,
        imageBytes: Int64 = 16 * 1024 * 1024 * 1024, layerCount: Int = 1024
    ) {
        self.manifestBytes = manifestBytes; self.configBytes = configBytes; self.blobBytes = blobBytes
        self.imageBytes = imageBytes; self.layerCount = layerCount
    }
}

public actor ImagePullService {
    private struct Envelope: Decodable { let mediaType: String? }

    private let http: RegistryHTTPClient
    private let content: ContentStore
    private let credentials: CredentialUploadService
    private let limits: ImagePullLimits
    private let preparer: (any ImagePreparer)?
    private var inflight: [String: Task<ResolvedImage, Error>] = [:]

    public init(
        http: RegistryHTTPClient, content: ContentStore,
        credentials: CredentialUploadService, limits: ImagePullLimits = ImagePullLimits(),
        preparer: (any ImagePreparer)? = nil
    ) {
        self.http = http; self.content = content
        self.credentials = credentials; self.limits = limits
        self.preparer = preparer
    }

    public func pull(
        reference raw: String, registryLoginID: String? = nil,
        operationID: String? = nil
    ) async throws -> ResolvedImage {
        let reference = try OCIReference.parse(raw)
        let key = reference.normalized + "\u{0}" + (registryLoginID ?? "")
        if let task = inflight[key] {
            let value = try await task.value
            if let prepared = value.prepared, let operationID, let preparer {
                try await preparer.retainPrepared(prepared, operationID: operationID)
            }
            return value
        }
        let http = http, content = content, credentials = credentials, limits = limits
        let preparer = preparer
        let task = Task<ResolvedImage, Error> {
            let credential: RegistryCredential?
            if let registryLoginID {
                credential = try await credentials.credential(id: registryLoginID)
                guard credential?.registry == reference.registry else { throw ImageError.unauthorized }
            } else { credential = nil }

            let top = try await http.fetchManifest(
                reference: reference, selector: reference.selector,
                credential: credential, maximumBytes: limits.manifestBytes)
            let topDigest = Self.digest(top.data)
            if reference.isDigest && topDigest != reference.selector {
                throw ImageError.digestMismatch(expected: reference.selector, actual: topDigest)
            }
            if let declared = top.headers["docker-content-digest"], declared != topDigest {
                throw ImageError.digestMismatch(expected: declared, actual: topDigest)
            }
            let topData = try StrictJSON.canonicalObject(top.data)
            let envelope = try JSONDecoder().decode(Envelope.self, from: topData)

            let manifestRaw: Data
            let manifestDigest: String
            if [OCIMediaType.index, OCIMediaType.dockerIndex].contains(envelope.mediaType) {
                let index = try JSONDecoder().decode(OCIIndex.self, from: topData)
                guard index.schemaVersion == 2, index.manifests.count <= 1024 else {
                    throw ImageError.invalidDescriptor
                }
                let supported = index.manifests.filter { $0.platform?.isSupported == true }
                guard supported.count == 1 else { throw ImageError.unsupportedArchitecture }
                let descriptor = supported[0]
                guard [OCIMediaType.manifest, OCIMediaType.dockerManifest]
                    .contains(descriptor.mediaType) else {
                    throw ImageError.unsupportedMediaType(descriptor.mediaType)
                }
                try Self.validateDescriptor(descriptor, maximum: Int64(limits.manifestBytes))
                let child = try await http.fetchManifest(
                    reference: reference, selector: descriptor.digest,
                    credential: credential, maximumBytes: limits.manifestBytes)
                guard Int64(child.data.count) == descriptor.size else {
                    throw ImageError.sizeMismatch(expected: descriptor.size, actual: Int64(child.data.count))
                }
                let childDigest = Self.digest(child.data)
                guard childDigest == descriptor.digest else {
                    throw ImageError.digestMismatch(expected: descriptor.digest, actual: childDigest)
                }
                _ = try StrictJSON.canonicalObject(child.data)
                manifestRaw = child.data
                manifestDigest = childDigest
            } else {
                manifestRaw = top.data; manifestDigest = topDigest
            }

            let manifestJSON = try StrictJSON.canonicalObject(manifestRaw)
            let manifest = try JSONDecoder().decode(OCIManifest.self, from: manifestJSON)
            guard manifest.schemaVersion == 2,
                  [OCIMediaType.manifest, OCIMediaType.dockerManifest].contains(manifest.mediaType),
                  manifest.layers.count <= limits.layerCount else {
                if manifest.layers.count > limits.layerCount { throw ImageError.tooManyLayers }
                throw ImageError.invalidDescriptor
            }
            guard [OCIMediaType.config, OCIMediaType.dockerConfig].contains(manifest.config.mediaType) else {
                throw ImageError.unsupportedMediaType(manifest.config.mediaType)
            }
            try Self.validateDescriptor(manifest.config, maximum: Int64(limits.configBytes))
            for layer in manifest.layers {
                guard OCIMediaType.layerPrefixes.contains(where: { layer.mediaType.hasPrefix($0) }) else {
                    throw ImageError.unsupportedMediaType(layer.mediaType)
                }
                try Self.validateDescriptor(layer, maximum: limits.blobBytes)
            }
            let compressed = try ([manifest.config] + manifest.layers).reduce(Int64(0)) { total, item in
                let (sum, overflow) = total.addingReportingOverflow(item.size)
                guard !overflow, sum <= limits.imageBytes else { throw ImageError.imageTooLarge }
                return sum
            }

            let manifestDescriptor = OCIDescriptor(
                mediaType: manifest.mediaType ?? OCIMediaType.manifest,
                digest: manifestDigest, size: Int64(manifestRaw.count))
            _ = try await content.ensure(descriptor: manifestDescriptor, kind: "oci-manifest") { url in
                try manifestRaw.write(to: url, options: .withoutOverwriting)
            }
            let all = [manifest.config] + manifest.layers
            for (index, descriptor) in all.enumerated() {
                let kind = index == 0 ? "oci-config" : "oci-layer"
                _ = try await content.ensure(descriptor: descriptor, kind: kind) { url in
                    try await http.fetchBlob(
                        reference: reference, descriptor: descriptor,
                        credential: credential, to: url, maximumBytes: min(descriptor.size, limits.blobBytes))
                }
            }
            var image = ResolvedImage(
                reference: reference.normalized, manifestDigest: manifestDigest,
                configDigest: manifest.config.digest,
                layerDigests: manifest.layers.map(\.digest), compressedBytes: compressed)
            if let preparer {
                let prepared = try await preparer.prepare(image: image, operationID: nil)
                image = ResolvedImage(
                    reference: image.reference, manifestDigest: image.manifestDigest,
                    configDigest: image.configDigest, layerDigests: image.layerDigests,
                    platform: image.platform, compressedBytes: image.compressedBytes,
                    prepared: prepared)
            }
            try await content.writeReference(image)
            return image
        }
        inflight[key] = task
        do {
            let value = try await task.value
            if let prepared = value.prepared, let operationID, let preparer {
                try await preparer.retainPrepared(prepared, operationID: operationID)
            }
            inflight[key] = nil; return value
        } catch {
            inflight[key] = nil; throw error
        }
    }

    public func resolveOffline(reference raw: String) async throws -> ResolvedImage {
        let image = try await content.resolveOffline(OCIReference.parse(raw))
        if let prepared = image.prepared, let preparer {
            try await preparer.validatePrepared(prepared)
        } else if preparer != nil {
            throw ImageError.contentUnavailable(image.reference)
        }
        return image
    }

    public func cachedImages() async throws -> [ResolvedImage] { try await content.listReferences() }

    /// C41 (#424): a job's or VM's image from the cache, without the
    /// registry: a tag that was pulled before is used as it was pulled (as
    /// `docker run` does; `koala image pull` refreshes it). The cached content
    /// and prepared image are checked as `resolveOffline` checks them, then
    /// the prepared image is kept for the operation, as `pull` keeps it.
    /// C41A: only an image the caller accepts (`fits`) is kept; one it
    /// doesn't is returned as nil and reserves nothing.
    public func resolveCached(
        reference raw: String, operationID: String,
        where fits: @Sendable (ResolvedImage) -> Bool = { _ in true }
    ) async throws -> ResolvedImage? {
        let image = try await resolveOffline(reference: raw)
        guard fits(image) else { return nil }
        if let prepared = image.prepared, let preparer {
            try await preparer.retainPrepared(prepared, operationID: operationID)
        }
        return image
    }

    private static func validateDescriptor(_ descriptor: OCIDescriptor, maximum: Int64) throws {
        guard OCIReference.validDigest(descriptor.digest), descriptor.size >= 0 else {
            throw ImageError.invalidDescriptor
        }
        guard descriptor.size <= maximum else { throw ImageError.responseTooLarge }
    }

    private static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
