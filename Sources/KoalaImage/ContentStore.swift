import Crypto
import KoalaSystem
import Foundation
import KoalaCore

public actor ContentStore {
    public typealias Fetch = @Sendable (_ stagingURL: URL) async throws -> Void

    public let root: URL
    private let blobs: URL
    private let staging: URL
    private let references: URL
    private let state: StateStore
    private var inflight: [String: Task<URL, Error>] = [:]

    public init(root: URL, state: StateStore) throws {
        self.root = root.standardizedFileURL
        self.blobs = self.root.appendingPathComponent("blobs/sha256", isDirectory: true)
        self.staging = self.root.appendingPathComponent(".staging", isDirectory: true)
        self.references = self.root.appendingPathComponent("references", isDirectory: true)
        self.state = state
        let directories = [
            self.root, self.root.appendingPathComponent("blobs", isDirectory: true),
            self.blobs, self.staging, self.references,
        ]
        for directory in directories {
            var existing = stat()
            if lstat(directory.path, &existing) == 0 {
                guard (existing.st_mode & S_IFMT) == S_IFDIR,
                      existing.st_uid == geteuid() else {
                    throw ImageError.filesystem("unsafe content directory")
                }
            } else if errno != ENOENT {
                throw ImageError.filesystem("inspect content directory")
            }
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try Self.requireOwnedDirectory(directory)
        }
    }

    public func ensure(
        descriptor: OCIDescriptor, kind: String, fetch: @escaping Fetch
    ) async throws -> URL {
        try Self.validate(descriptor)
        if let ready = try? await readyURL(descriptor: descriptor) { return ready }
        if let task = inflight[descriptor.digest] { return try await task.value }
        let root = root, blobs = blobs, staging = staging, state = state
        let task = Task<URL, Error> {
            let temporary = staging.appendingPathComponent(UUID().uuidString.lowercased())
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await fetch(temporary)
            let observed = try Self.inspect(temporary)
            guard observed.bytes == descriptor.size else {
                throw ImageError.sizeMismatch(expected: descriptor.size, actual: observed.bytes)
            }
            guard observed.digest == descriptor.digest else {
                throw ImageError.digestMismatch(
                    expected: descriptor.digest, actual: observed.digest)
            }
            guard chmod(temporary.path, 0o400) == 0 else {
                throw ImageError.filesystem("chmod staging content")
            }
            try Self.syncFile(temporary)
            FaultPoints.hit("image.content-staged")
            let final = blobs.appendingPathComponent(String(descriptor.digest.dropFirst(7)))
            if link(temporary.path, final.path) != 0 && errno != EEXIST {
                throw ImageError.filesystem("exclusive content publication")
            }
            FaultPoints.hit("image.content-linked")
            let finalObserved = try Self.inspect(final)
            guard finalObserved == observed else {
                throw ImageError.contentUnavailable(descriptor.digest)
            }
            try Self.syncDirectory(blobs)
            let relative = final.path.replacingOccurrences(of: root.path + "/", with: "")
            try await state.recordArtifact(ArtifactRecord(
                digest: descriptor.digest, kind: kind, relativePath: relative,
                logicalBytes: descriptor.size, verifiedAt: Self.timestamp()))
            return final
        }
        inflight[descriptor.digest] = task
        do {
            let value = try await task.value
            inflight[descriptor.digest] = nil
            return value
        } catch {
            inflight[descriptor.digest] = nil
            throw error
        }
    }

    /// S04A2B1: at startup, before anything is served. Staging is in use only
    /// during a fetch, and a blob whose row was never written (a crash between
    /// the link and the row) is never used, since the row is the authority,
    /// and never pruned. Both are removed. Returns how many entries went.
    public func recover() async throws -> Int {
        var removed = try StoreSweep.empty(staging)
        let recorded = Set(try await state.artifacts().map(\.relativePath))
        for name in try StoreSweep.entries(blobs) where !recorded.contains("blobs/sha256/" + name) {
            try StoreSweep.remove(blobs.appendingPathComponent(name)); removed += 1
        }
        if removed > 0 { try Self.syncDirectory(blobs) }
        return removed
    }

    public func readyURL(descriptor: OCIDescriptor) async throws -> URL {
        try Self.validate(descriptor)
        let record: ArtifactRecord
        do { record = try await state.artifact(digest: descriptor.digest) }
        catch { throw ImageError.contentUnavailable(descriptor.digest) }
        guard record.logicalBytes == descriptor.size,
              record.relativePath == "blobs/sha256/\(descriptor.digest.dropFirst(7))" else {
            throw ImageError.contentUnavailable(descriptor.digest)
        }
        let url = root.appendingPathComponent(record.relativePath)
        let observed = try Self.inspect(url)
        guard observed.bytes == descriptor.size, observed.digest == descriptor.digest else {
            throw ImageError.contentUnavailable(descriptor.digest)
        }
        return url
    }

    public func writeReference(_ image: ResolvedImage) throws {
        let data = try JSONEncoder.sorted.encode(image)
        let name = SHA256.hash(data: Data(image.reference.utf8)).hex
        let temporary = staging.appendingPathComponent("reference-\(UUID().uuidString.lowercased())")
        let final = references.appendingPathComponent("\(name).json")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        guard chmod(temporary.path, 0o400) == 0 else {
            throw ImageError.filesystem("chmod reference")
        }
        try Self.syncFile(temporary)
        if rename(temporary.path, final.path) != 0 {
            throw ImageError.filesystem("publish reference")
        }
        try Self.syncDirectory(references)
    }

    public func resolveOffline(_ reference: OCIReference) async throws -> ResolvedImage {
        let name = SHA256.hash(data: Data(reference.normalized.utf8)).hex
        let url = references.appendingPathComponent("\(name).json")
        guard let data = try? Data(contentsOf: url),
              let image = try? JSONDecoder().decode(ResolvedImage.self, from: data),
              image.reference == reference.normalized else {
            throw ImageError.contentUnavailable(reference.normalized)
        }
        var layers: [OCIDescriptor] = []
        for digest in image.layerDigests {
            let record = try await state.artifact(digest: digest)
            layers.append(OCIDescriptor(
                mediaType: "layer", digest: digest,
                size: record.logicalBytes, platform: nil))
        }
        let descriptors = [
            OCIDescriptor(mediaType: OCIMediaType.manifest, digest: image.manifestDigest,
                          size: try await state.artifact(digest: image.manifestDigest).logicalBytes,
                          platform: nil),
            OCIDescriptor(mediaType: OCIMediaType.config, digest: image.configDigest,
                          size: try await state.artifact(digest: image.configDigest).logicalBytes,
                          platform: nil),
        ] + layers
        for descriptor in descriptors { _ = try await readyURL(descriptor: descriptor) }
        return image
    }

    public func listReferences() throws -> [ResolvedImage] {
        try FileManager.default.contentsOfDirectory(
            at: references, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]).compactMap { url in
                guard url.pathExtension == "json" else { return nil }
                return try? JSONDecoder().decode(ResolvedImage.self, from: Data(contentsOf: url))
            }.sorted { $0.reference < $1.reference }
    }

    public func configurationData(
        for image: ResolvedImage, maximumBytes: Int = 1_048_576
    ) async throws -> Data {
        let record = try await state.artifact(digest: image.configDigest)
        guard record.kind == "oci-config", record.logicalBytes >= 0,
              record.logicalBytes <= Int64(maximumBytes) else {
            throw ImageError.contentUnavailable(image.configDigest)
        }
        let descriptor = OCIDescriptor(
            mediaType: OCIMediaType.config, digest: image.configDigest,
            size: record.logicalBytes)
        let url = try await readyURL(descriptor: descriptor)
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count <= maximumBytes else { throw ImageError.responseTooLarge }
        return data
    }

    private static func validate(_ descriptor: OCIDescriptor) throws {
        guard OCIReference.validDigest(descriptor.digest), descriptor.size >= 0 else {
            throw ImageError.invalidDescriptor
        }
    }

    private static func inspect(_ url: URL) throws -> (digest: String, bytes: Int64) {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid() else {
            throw ImageError.contentUnavailable(url.lastPathComponent)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ImageError.contentUnavailable(url.lastPathComponent)
        }
        defer { try? handle.close() }
        var hash = SHA256(), count: Int64 = 0
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hash.update(data: data); count += Int64(data.count)
        }
        return ("sha256:" + hash.finalize().hex, count)
    }

    private static func syncFile(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ImageError.filesystem("open for fsync") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw ImageError.filesystem("fsync file") }
    }

    private static func requireOwnedDirectory(_ url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid() else {
            throw ImageError.filesystem("unsafe content directory")
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0 else { throw ImageError.filesystem("open directory") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw ImageError.filesystem("fsync directory") }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// S04A2B1: the startup sweep's file operations. `removeItem` removes a
/// symbolic link itself, never what it points to.
enum StoreSweep {
    static func entries(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    static func remove(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    /// Removes every entry in DIRECTORY except KEEPING; returns how many.
    static func empty(_ directory: URL, keeping: Set<String> = []) throws -> Int {
        var removed = 0
        for name in try entries(directory) where !keeping.contains(name) {
            try remove(directory.appendingPathComponent(name)); removed += 1
        }
        return removed
    }
}
