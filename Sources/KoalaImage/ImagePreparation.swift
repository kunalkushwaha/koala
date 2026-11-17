import Crypto
import KoalaSystem
import Foundation
import KoalaAPI
import KoalaCore

public protocol ImagePreparer: Sendable {
    func prepare(image: ResolvedImage, operationID: String?) async throws -> PreparedImageInfo
    func validatePrepared(_ info: PreparedImageInfo) async throws
    func retainPrepared(_ info: PreparedImageInfo, operationID: String) async throws
    /// W10A: the prepared image's `/etc/passwd` and `/etc/group`, if any.
    func users(for image: ResolvedImage) async -> ImageUserFiles?
}

extension ImagePreparer {
    public func users(for image: ResolvedImage) async -> ImageUserFiles? { nil }
}

public struct PruneResult: Codable, Equatable, Sendable {
    public let artifactsRemoved: Int
    public let allocatedBytesReclaimed: Int64
}

public actor ImagePreparationService: ImagePreparer {
    /// W10A: `+koala-w10a.1` records the image's users with each prepared image.
    public static let builderVersion = "containerization-0.47.0+koala-w10a.1"
    public static let formatVersion = "ext4-v1"

    private struct RootfsConfig: Decodable {
        struct Rootfs: Decodable { let type: String; let diff_ids: [String] }
        let rootfs: Rootfs
    }
    private struct KeyRecord: Codable {
        let cacheKey: String
        let manifestDigest: String
        let artifactDigest: String
        let logicalBytes: Int64
        let allocatedBytes: Int64
        let builderVersion: String
        let formatVersion: String
        let users: ImageUserFiles?
    }

    private let imageRoot: URL
    private let preparedRoot: URL
    private let blobs: URL
    private let keys: URL
    private let staging: URL
    private let trash: URL
    private let state: StateStore
    private let content: ContentStore
    private let extractor: ExtractorClient
    private let limits: ExtractionLimits
    private var inflight: [String: Task<PreparedImageInfo, Error>] = [:]

    public init(
        imageRoot: URL, state: StateStore, content: ContentStore,
        extractorExecutable: URL, limits: ExtractionLimits = ExtractionLimits(),
        extractorIdentifier: String? = nil
    ) throws {
        self.imageRoot = imageRoot.standardizedFileURL
        self.preparedRoot = self.imageRoot.appendingPathComponent("prepared", isDirectory: true)
        self.blobs = self.preparedRoot.appendingPathComponent("blobs/sha256", isDirectory: true)
        self.keys = self.preparedRoot.appendingPathComponent("keys", isDirectory: true)
        self.staging = self.preparedRoot.appendingPathComponent(".staging", isDirectory: true)
        self.trash = self.preparedRoot.appendingPathComponent(".trash", isDirectory: true)
        self.state = state; self.content = content; self.limits = limits
        self.extractor = ExtractorClient(
            executable: extractorExecutable,
            workingDirectory: self.staging.appendingPathComponent("channels", isDirectory: true),
            identifier: extractorIdentifier)
        for directory in [
            self.preparedRoot, self.preparedRoot.appendingPathComponent("blobs"),
            self.blobs, self.keys, self.staging, self.trash,
            self.staging.appendingPathComponent("channels"),
        ] {
            try Self.createSecureDirectory(directory)
        }
    }

    public func prepare(
        image: ResolvedImage, operationID: String? = nil
    ) async throws -> PreparedImageInfo {
        let key = Self.cacheKey(manifestDigest: image.manifestDigest, platform: image.platform)
        if let existing = try? await ready(key: key) {
            if let operationID {
                try await state.addArtifactReference(
                    digest: existing.artifactDigest, ownerKind: .operation, ownerID: operationID)
            }
            return existing
        }
        if let task = inflight[key] {
            let value = try await task.value
            if let operationID {
                try await state.addArtifactReference(
                    digest: value.artifactDigest, ownerKind: .operation, ownerID: operationID)
            }
            return value
        }
        let task = Task<PreparedImageInfo, Error> {
            let inputs = try await self.inputs(for: image)
            let report = try await self.invoke(inputs: inputs, output: nil, outputBytes: 0, inspect: true)
            let capacity = try Self.capacity(expandedBytes: report.expandedBytes)
            let output = self.staging.appendingPathComponent("ext4-\(UUID().uuidString.lowercased())")
            defer { try? FileManager.default.removeItem(at: output) }
            let descriptor = open(output.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw ImageError.filesystem("create ext4 staging") }
            defer { close(descriptor) }
            let built = try await self.invoke(
                inputs: inputs, output: descriptor, outputBytes: capacity, inspect: false)
            guard built == report else {
                throw ImageError.extractionRejected("archive changed between helper passes")
            }
            guard fsync(descriptor) == 0, chmod(output.path, 0o400) == 0 else {
                throw ImageError.filesystem("seal ext4 staging")
            }
            let observed = try Self.inspectFile(output)
            let final = self.blobs.appendingPathComponent(String(observed.digest.dropFirst(7)))
            if link(output.path, final.path) != 0 && errno != EEXIST {
                throw ImageError.filesystem("publish prepared image")
            }
            FaultPoints.hit("image.prepared-linked")
            let finalObserved = try Self.inspectFile(final)
            guard finalObserved.digest == observed.digest,
                  finalObserved.logicalBytes == observed.logicalBytes else {
                throw ImageError.contentUnavailable(observed.digest)
            }
            try Self.syncDirectory(self.blobs)
            let relative = final.path.replacingOccurrences(of: self.imageRoot.path + "/", with: "")
            try await self.state.recordArtifact(ArtifactRecord(
                digest: observed.digest, kind: "prepared-ext4", relativePath: relative,
                logicalBytes: observed.logicalBytes, verifiedAt: Self.timestamp()))
            if let operationID {
                try await self.state.addArtifactReference(
                    digest: observed.digest, ownerKind: .operation, ownerID: operationID)
            }
            FaultPoints.hit("image.prepared-recorded")
            let info = PreparedImageInfo(
                cacheKey: key, artifactDigest: observed.digest,
                logicalBytes: observed.logicalBytes, allocatedBytes: finalObserved.allocatedBytes,
                builderVersion: Self.builderVersion, formatVersion: Self.formatVersion)
            try self.writeKeyRecord(KeyRecord(
                cacheKey: key, manifestDigest: image.manifestDigest,
                artifactDigest: info.artifactDigest, logicalBytes: info.logicalBytes,
                allocatedBytes: info.allocatedBytes, builderVersion: info.builderVersion,
                formatVersion: info.formatVersion, users: report.users))
            return info
        }
        inflight[key] = task
        do { let value = try await task.value; inflight[key] = nil; return value }
        catch { inflight[key] = nil; throw error }
    }

    /// S04A2B1: at startup, before anything is served (no preparation is in
    /// flight, and an orphaned extractor of a crashed manager exits by
    /// itself). Removes what a crash left: staging (an ext4 being built, a key
    /// record being written, helper channels), the prune trash, and prepared
    /// blobs whose row was never written or was already deleted. Returns how
    /// many entries went.
    public func recover() async throws -> Int {
        let channels = staging.appendingPathComponent("channels", isDirectory: true)
        var removed = try StoreSweep.empty(staging, keeping: ["channels"])
        removed += try StoreSweep.empty(channels)
        removed += try StoreSweep.empty(trash)
        let recorded = Set(try await state.artifacts(kind: "prepared-ext4").map(\.relativePath))
        var orphans = 0
        for name in try StoreSweep.entries(blobs)
        where !recorded.contains("prepared/blobs/sha256/" + name) {
            try StoreSweep.remove(blobs.appendingPathComponent(name)); orphans += 1
        }
        if orphans > 0 { try Self.syncDirectory(blobs) }
        return removed + orphans
    }

    public func validatePrepared(_ info: PreparedImageInfo) async throws {
        let record = try await state.artifact(digest: info.artifactDigest)
        guard record.kind == "prepared-ext4", record.logicalBytes == info.logicalBytes,
              record.relativePath == "prepared/blobs/sha256/\(info.artifactDigest.dropFirst(7))",
              info.builderVersion == Self.builderVersion,
              info.formatVersion == Self.formatVersion else {
            throw ImageError.contentUnavailable(info.artifactDigest)
        }
        let observed = try Self.inspectFile(imageRoot.appendingPathComponent(record.relativePath))
        guard observed.digest == info.artifactDigest,
              observed.logicalBytes == info.logicalBytes else {
            throw ImageError.contentUnavailable(info.artifactDigest)
        }
    }

    public func retainPrepared(_ info: PreparedImageInfo, operationID: String) async throws {
        try await validatePrepared(info)
        try await state.addArtifactReference(
            digest: info.artifactDigest, ownerKind: .operation, ownerID: operationID)
    }

    public func prune() async throws -> PruneResult {
        let protected = try await state.protectedArtifactDigests()
        let candidates = try await state.artifacts(kind: "prepared-ext4")
        var removed = 0, reclaimed: Int64 = 0
        for artifact in candidates where !protected.contains(artifact.digest) {
            let source = imageRoot.appendingPathComponent(artifact.relativePath)
            let observed = try Self.inspectFile(source)
            guard observed.digest == artifact.digest else {
                throw ImageError.contentUnavailable(artifact.digest)
            }
            guard try await state.deleteArtifactIfUnreferenced(digest: artifact.digest) else { continue }
            let destination = trash.appendingPathComponent(UUID().uuidString.lowercased())
            guard rename(source.path, destination.path) == 0 else {
                throw ImageError.filesystem("move prepared artifact to trash")
            }
            try removeKeyRecords(artifactDigest: artifact.digest)
            try FileManager.default.removeItem(at: destination)
            try Self.syncDirectory(blobs); try Self.syncDirectory(trash)
            removed += 1; reclaimed += observed.allocatedBytes
        }
        return PruneResult(artifactsRemoved: removed, allocatedBytesReclaimed: reclaimed)
    }

    public func users(for image: ResolvedImage) async -> ImageUserFiles? {
        let key = Self.cacheKey(manifestDigest: image.manifestDigest, platform: image.platform)
        guard let data = try? Data(contentsOf: keyURL(key)),
              let record = try? JSONDecoder().decode(KeyRecord.self, from: data),
              record.cacheKey == key, record.manifestDigest == image.manifestDigest,
              record.builderVersion == Self.builderVersion else { return nil }
        return record.users
    }

    private func ready(key: String) async throws -> PreparedImageInfo {
        let record = try JSONDecoder().decode(
            KeyRecord.self, from: Data(contentsOf: keyURL(key)))
        guard record.cacheKey == key, record.builderVersion == Self.builderVersion,
              record.formatVersion == Self.formatVersion else {
            throw ImageError.contentUnavailable(key)
        }
        let info = PreparedImageInfo(
            cacheKey: key, artifactDigest: record.artifactDigest,
            logicalBytes: record.logicalBytes, allocatedBytes: record.allocatedBytes,
            builderVersion: record.builderVersion, formatVersion: record.formatVersion)
        try await validatePrepared(info)
        return info
    }

    private func inputs(for image: ResolvedImage) async throws -> (layers: [OCIDescriptor], diffIDs: [String], urls: [URL]) {
        let manifestRecord = try await state.artifact(digest: image.manifestDigest)
        let manifestURL = imageRoot.appendingPathComponent(manifestRecord.relativePath)
        // S02A2B1: both are read whole, so their sizes are checked first.
        let pull = ImagePullLimits()
        let storedManifest = try Self.inspectFile(manifestURL)
        guard manifestRecord.kind == "oci-manifest",
              manifestRecord.relativePath == "blobs/sha256/\(image.manifestDigest.dropFirst(7))",
              storedManifest.digest == image.manifestDigest else {
            throw ImageError.contentUnavailable(image.manifestDigest)
        }
        guard storedManifest.logicalBytes <= Int64(pull.manifestBytes) else { throw ImageError.responseTooLarge }
        let manifest = try JSONDecoder().decode(
            OCIManifest.self,
            from: StrictJSON.canonicalObject(Data(contentsOf: manifestURL)))
        guard manifest.layers.map(\.digest) == image.layerDigests else {
            throw ImageError.invalidDescriptor
        }
        guard manifest.config.size <= Int64(pull.configBytes) else { throw ImageError.responseTooLarge }
        let configURL = try await content.readyURL(descriptor: manifest.config)
        let storedConfig = try Self.inspectFile(configURL)
        guard storedConfig.digest == manifest.config.digest else {
            throw ImageError.contentUnavailable(manifest.config.digest)
        }
        guard storedConfig.logicalBytes <= Int64(pull.configBytes) else { throw ImageError.responseTooLarge }
        let config = try JSONDecoder().decode(
            RootfsConfig.self,
            from: StrictJSON.canonicalObject(Data(contentsOf: configURL)))
        guard config.rootfs.type == "layers",
              config.rootfs.diff_ids.count == manifest.layers.count,
              config.rootfs.diff_ids.allSatisfy(OCIReference.validDigest) else {
            throw ImageError.extractionRejected("invalid config rootfs DiffIDs")
        }
        var urls: [URL] = []
        for layer in manifest.layers {
            _ = try LayerCompression.mediaType(layer.mediaType)
            urls.append(try await content.readyURL(descriptor: layer))
        }
        return (manifest.layers, config.rootfs.diff_ids, urls)
    }

    private func invoke(
        inputs: (layers: [OCIDescriptor], diffIDs: [String], urls: [URL]),
        output: Int32?, outputBytes: Int64, inspect: Bool
    ) async throws -> ExtractionReport {
        var opened: [Int32] = [], mappings: [Int32] = []
        defer { for descriptor in opened { close(descriptor) } }
        var layers: [ExtractionLayer] = []
        guard inputs.layers.count <= limits.maximumLayers else { throw ImageError.tooManyLayers }
        for index in inputs.layers.indices {
            let source = open(inputs.urls[index].path, O_RDONLY | O_NOFOLLOW)
            guard source >= 0 else { throw ImageError.filesystem("open verified layer") }
            opened.append(source)
            let scratch = try Self.temporaryDescriptor(in: staging, prefix: "layer")
            opened.append(scratch)
            mappings.append(source); mappings.append(scratch)
            layers.append(ExtractionLayer(
                descriptor: inputs.layers[index], diffID: inputs.diffIDs[index],
                inputDescriptor: source, scratchDescriptor: scratch))
        }
        if let output { mappings.append(output) }
        let plan = ExtractionPlan(
            layers: layers, outputDescriptor: output ?? -1,
            outputBytes: outputBytes, limits: limits)
        return try await extractor.run(plan: plan, descriptors: mappings, inspectOnly: inspect)
    }

    private func writeKeyRecord(_ record: KeyRecord) throws {
        let temporary = staging.appendingPathComponent("key-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(record).write(to: temporary, options: .withoutOverwriting)
        guard chmod(temporary.path, 0o400) == 0,
              rename(temporary.path, keyURL(record.cacheKey).path) == 0 else {
            throw ImageError.filesystem("publish prepared key")
        }
        try Self.syncDirectory(keys)
    }

    private func removeKeyRecords(artifactDigest: String) throws {
        for url in try FileManager.default.contentsOfDirectory(
            at: keys, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(KeyRecord.self, from: data),
                  record.artifactDigest == artifactDigest else { continue }
            try FileManager.default.removeItem(at: url)
        }
        try Self.syncDirectory(keys)
    }

    private func keyURL(_ key: String) -> URL {
        keys.appendingPathComponent("\(key.dropFirst(7)).json")
    }

    private static func cacheKey(manifestDigest: String, platform: String) -> String {
        let object = "{\"builderVersion\":\"\(builderVersion)\",\"formatVersion\":\"\(formatVersion)\",\"manifestDigest\":\"\(manifestDigest)\",\"platform\":\"\(platform)\"}"
        return "sha256:" + SHA256.hash(data: Data(object.utf8)).hex
    }

    private static func capacity(expandedBytes: Int64) throws -> Int64 {
        let (headroom, overflow) = expandedBytes.addingReportingOverflow(max(32 * 1024 * 1024, expandedBytes / 5))
        guard !overflow else { throw ImageError.expansionLimit }
        let value = max(128 * 1024 * 1024, headroom)
        let aligned = (value + 4095) / 4096 * 4096
        guard aligned <= 40 * 1024 * 1024 * 1024 else { throw ImageError.expansionLimit }
        return aligned
    }

    private static func temporaryDescriptor(in directory: URL, prefix: String) throws -> Int32 {
        let url = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased())")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ImageError.filesystem("create layer staging") }
        guard unlink(url.path) == 0 else { close(descriptor); throw ImageError.filesystem("unlink layer staging") }
        return descriptor
    }

    private static func inspectFile(_ url: URL) throws -> (digest: String, logicalBytes: Int64, allocatedBytes: Int64) {
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              (status.st_mode & 0o777) == 0o400,
              status.st_uid == geteuid() else { throw ImageError.contentUnavailable(url.lastPathComponent) }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        try FileChunks.forEach(handle, size: 1024 * 1024) { hash.update(data: $0) }  // MAC16: one chunk live at a time
        return ("sha256:" + hash.finalize().hex, Int64(status.st_size), Int64(status.st_blocks) * 512)
    }

    private static func createSecureDirectory(_ url: URL) throws {
        var status = stat()
        if lstat(url.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == geteuid() else {
                throw ImageError.filesystem("unsafe prepared directory")
            }
        } else if errno != ENOENT { throw ImageError.filesystem("inspect prepared directory") }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0 else { throw ImageError.filesystem("open prepared directory") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw ImageError.filesystem("sync prepared directory") }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
