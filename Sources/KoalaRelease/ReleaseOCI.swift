#if canImport(Compression)
import Compression
#else
import zlib
#endif
import Foundation
import KoalaSystem
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The OCI form of a release (R01C): every file DEFLATE-compressed and split
/// into chunks of at most 32 MiB, one layer per chunk.
public enum ReleaseOCI {
    public static let artifactType = "application/vnd.koala.runtime.release.v1"
    public static let chunkMediaType = "application/vnd.koala.runtime.chunk.v1+deflate"
    public static let manifestMediaType = "application/vnd.oci.image.manifest.v1+json"
    public static let emptyMediaType = "application/vnd.oci.empty.v1+json"
    public static let emptyConfig = Data("{}".utf8)
    public static let maximumChunkBytes = 32 * 1_048_576
    /// S02A2B1: the signed index and its signature are read before anything
    /// is trusted; real ones are a few KiB and a few hundred bytes.
    public static let maximumIndexBytes: Int64 = 1 << 20
    public static let maximumSignatureBytes: Int64 = 64 << 10

    public struct Layer: Codable, Equatable {
        public let mediaType: String
        public let digest: String
        public let size: Int64
        public let annotations: [String: String]
    }

    struct Descriptor: Codable { let mediaType: String; let digest: String; let size: Int64 }

    public struct Manifest: Codable {
        var schemaVersion = 2
        var mediaType = ReleaseOCI.manifestMediaType
        var artifactType = ReleaseOCI.artifactType
        let config: Descriptor
        public let layers: [Layer]
        public let annotations: [String: String]
    }

    // MARK: publish

    public struct Published { public let reference: String; public let uploaded: Int; public let reused: Int; public let largestBlob: Int64 }

    public static func publish(release: URL, trust: [String: Data], client: ReleaseRegistryClient,
                               tag: String, scratch: URL) async throws -> Published {
        let verified = try ReleaseVerifier.verify(release, trust: trust)
        try ReleaseFiles.directory(scratch)
        var files = verified.index.files.map(\.path) + [ReleaseIndex.fileName, ReleaseIndex.signatureName]
        files.sort()
        var layers: [Layer] = [], uploaded = 0, reused = 0, largest: Int64 = 0
        for path in files {
            let source = release.appendingPathComponent(path)
            let sha = try ReleaseFiles.sha256(source), size = try ReleaseFiles.size(source)
            let chunks = try compress(source, into: scratch.appendingPathComponent(sha))
            for (index, chunk) in chunks.enumerated() {
                let digest = "sha256:" + (try ReleaseFiles.sha256(chunk)), chunkSize = try ReleaseFiles.size(chunk)
                largest = max(largest, chunkSize)
                if try await client.blobExists(digest) { reused += 1 } else {
                    try await client.uploadBlob(chunk, digest: digest); uploaded += 1
                }
                layers.append(Layer(mediaType: chunkMediaType, digest: digest, size: chunkSize, annotations: [
                    "org.opencontainers.image.title": path, "dev.koala.chunk.index": String(index),
                    "dev.koala.chunk.count": String(chunks.count), "dev.koala.file.sha256": sha,
                    "dev.koala.file.size": String(size),
                ]))
                try FileManager.default.removeItem(at: chunk)
            }
        }
        let configDigest = "sha256:" + ReleaseFiles.sha256(emptyConfig)
        if !(try await client.blobExists(configDigest)) {
            let file = scratch.appendingPathComponent("config.json")
            try ReleaseFiles.write(emptyConfig, to: file)
            try await client.uploadBlob(file, digest: configDigest)
            uploaded += 1
        } else {
            reused += 1
        }
        let manifest = Manifest(
            config: Descriptor(mediaType: emptyMediaType, digest: configDigest, size: Int64(emptyConfig.count)),
            layers: layers, annotations: ["dev.koala.release.version": verified.index.version])
        let data = try ReleaseJSON.encode(manifest)
        _ = try await client.putManifest(data, mediaType: manifestMediaType, reference: tag)
        let digest = try await client.putManifest(data, mediaType: manifestMediaType,
                                                  reference: "sha256:" + ReleaseFiles.sha256(data))
        return Published(reference: "\(client.registry)/\(client.repository)@\(digest)",
                         uploaded: uploaded, reused: reused, largestBlob: largest)
    }

    // MARK: pull

    public struct Pulled { public let downloadedFiles: Int; public let keptFiles: Int; public let verified: VerifiedRelease }

    /// Pulls a release by manifest digest into `output`. Files already
    /// present with the signed digest are kept (an interrupted pull resumes).
    public static func pull(digest: String, client: ReleaseRegistryClient, trust: [String: Data],
                            output: URL) async throws -> Pulled {
        guard digest.hasPrefix("sha256:") else { throw ReleaseError.invalid("pull by digest (sha256:…)") }
        let data = try await client.manifest(digest)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == 2, manifest.artifactType == artifactType else {
            throw ReleaseError.verification("not a Koala runtime release manifest")
        }
        var files: [String: [Layer]] = [:]
        for layer in manifest.layers {
            // L10G: the digest names a file below (`.pull/<hex>`): its form is checked.
            guard layer.mediaType == chunkMediaType, layer.size <= Int64(maximumChunkBytes) + 1_048_576,
                  layer.digest.utf8.count == 71, layer.digest.hasPrefix("sha256:"),
                  layer.digest.utf8.dropFirst(7).allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }),
                  let path = layer.annotations["org.opencontainers.image.title"], safe(path) else {
                throw ReleaseError.verification("unexpected layer in the release manifest")
            }
            files[path, default: []].append(layer)
        }
        try ReleaseFiles.directory(output)
        let partial = output.appendingPathComponent(".pull")
        try ReleaseFiles.directory(partial)

        // The signed index first: nothing else is trusted before it verifies.
        // Each is one small chunk that inflates to a small file.
        for (name, limit) in [(ReleaseIndex.fileName, maximumIndexBytes), (ReleaseIndex.signatureName, maximumSignatureBytes)] {
            guard let layers = files[name] else { throw ReleaseError.verification("the manifest has no \(name)") }
            guard layers.count == 1 else { throw ReleaseError.verification("\(name) must be one chunk") }
            guard layers[0].size <= limit else { throw ReleaseError.verification("\(name) is larger than \(limit) bytes") }
            try await fetch(layers, client: client, to: output.appendingPathComponent(name), partial: partial,
                            maximumBytes: limit)
        }
        let indexData = try ReleaseFiles.read(output.appendingPathComponent(ReleaseIndex.fileName), maximumBytes: maximumIndexBytes)
        _ = try ReleaseSignature.verify(
            ReleaseFiles.read(output.appendingPathComponent(ReleaseIndex.signatureName), maximumBytes: maximumSignatureBytes),
            payload: indexData, trust: trust)
        let index = try JSONDecoder().decode(ReleaseIndex.self, from: indexData)
        guard Set(files.keys) == Set(index.files.map(\.path) + [ReleaseIndex.fileName, ReleaseIndex.signatureName]) else {
            throw ReleaseError.verification("the manifest's files differ from the signed index")
        }
        var downloaded = 0, kept = 0
        for file in index.files {
            let target = output.appendingPathComponent(file.path)
            if (try? ReleaseFiles.size(target)) == file.sizeBytes, (try? ReleaseFiles.sha256(target)) == file.sha256 {
                kept += 1; continue
            }
            var directory = target.deletingLastPathComponent()
            var missing: [URL] = []
            while !FileManager.default.fileExists(atPath: directory.path) { missing.append(directory); directory.deleteLastPathComponent() }
            for item in missing.reversed() { try ReleaseFiles.directory(item) }
            let layers = files[file.path]!
            guard layers.allSatisfy({ $0.annotations["dev.koala.file.sha256"] == file.sha256 }) else {
                throw ReleaseError.verification("\(file.path): the manifest names another digest than the index")
            }
            // DEFLATE barely grows incompressible data, so a signed size needs
            // at most this many 32 MiB chunks.
            guard file.sizeBytes >= 0, layers.count <= Int(file.sizeBytes / Int64(maximumChunkBytes)) + 2 else {
                throw ReleaseError.verification("\(file.path): more chunks than its signed size needs")
            }
            try await fetch(layers, client: client, to: target, partial: partial, maximumBytes: file.sizeBytes)
            guard try ReleaseFiles.size(target) == file.sizeBytes, try ReleaseFiles.sha256(target) == file.sha256 else {
                try? FileManager.default.removeItem(at: target)
                throw ReleaseError.verification("\(file.path) does not match the signed index")
            }
            downloaded += 1
        }
        try FileManager.default.removeItem(at: partial)
        return Pulled(downloadedFiles: downloaded, keptFiles: kept,
                      verified: try ReleaseVerifier.verify(output, trust: trust))
    }

    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains { $0 == ".." || $0 == "." || $0.hasPrefix(".") }
    }

    private static func fetch(_ layers: [Layer], client: ReleaseRegistryClient, to target: URL, partial: URL,
                              maximumBytes: Int64) async throws {
        let ordered = layers.sorted { Int($0.annotations["dev.koala.chunk.index"] ?? "") ?? 0 < Int($1.annotations["dev.koala.chunk.index"] ?? "") ?? 0 }
        guard ordered.enumerated().allSatisfy({ $0.element.annotations["dev.koala.chunk.index"] == String($0.offset)
                && $0.element.annotations["dev.koala.chunk.count"] == String(ordered.count) }) else {
            throw ReleaseError.verification("\(target.lastPathComponent): incomplete chunk list")
        }
        var chunks: [URL] = []
        for layer in ordered {
            let chunk = partial.appendingPathComponent(String(layer.digest.dropFirst(7)))
            if (try? ReleaseFiles.size(chunk)) != layer.size || (try? "sha256:" + ReleaseFiles.sha256(chunk)) != layer.digest {
                try await client.blob(layer.digest, size: layer.size, to: chunk)
            }
            chunks.append(chunk)
        }
        let staging = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).pulling")
        try? FileManager.default.removeItem(at: staging)
        do { try decompress(chunks, to: staging, maximumBytes: maximumBytes) }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        guard rename(staging.path, target.path) == 0 else { throw ReleaseError.invalid("publish \(target.path)") }
        for chunk in chunks { try? FileManager.default.removeItem(at: chunk) }
    }

    // MARK: compression

    /// Compresses `source` (raw DEFLATE) into chunk files of at most 32 MiB.
    static func compress(_ source: URL, into prefix: URL) throws -> [URL] {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        var chunks: [URL] = []
        var current: FileHandle?, currentBytes = 0
        func emit(_ data: Data) throws {
            var offset = 0
            while offset < data.count {
                if current == nil || currentBytes == maximumChunkBytes {
                    try current?.close()
                    let url = URL(fileURLWithPath: prefix.path + ".\(chunks.count)")
                    try ReleaseFiles.write(Data(), to: url)
                    current = try FileHandle(forWritingTo: url); currentBytes = 0; chunks.append(url)
                }
                let take = min(data.count - offset, maximumChunkBytes - currentBytes)
                try current!.write(contentsOf: data.subdata(in: offset..<offset + take))
                offset += take; currentBytes += take
            }
        }
        try stream(.encode) { _ in try FileChunks.next(input, size: 1 << 20) } output: { try emit($0) }  // MAC16
        try current?.close()
        return chunks
    }

    /// Decompresses the concatenated chunks into `target`, leaving runs of
    /// zero blocks as holes, and stops once the output passes `maximumBytes`.
    static func decompress(_ chunks: [URL], to target: URL, maximumBytes: Int64 = .max) throws {
        let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ReleaseError.invalid("create \(target.path): errno \(errno)") }
        defer { close(descriptor) }
        var length: off_t = 0
        let block = 65_536
        var pending = Data()
        func flush(_ data: Data, final: Bool) throws {
            pending.append(data)
            while pending.count >= block || (final && !pending.isEmpty) {
                let take = min(block, pending.count)
                guard Int64(length) + Int64(take) <= maximumBytes else {
                    throw ReleaseError.verification("\(target.lastPathComponent) is larger than \(maximumBytes) bytes")
                }
                let piece = pending.prefix(take)
                if piece.allSatisfy({ $0 == 0 }) {
                    length += off_t(take)
                } else {
                    try piece.withUnsafeBytes { buffer in
                        var written = 0
                        while written < take {
                            let result = pwrite(descriptor, buffer.baseAddress! + written, take - written, length + off_t(written))
                            guard result > 0 else { throw ReleaseError.invalid("write \(target.path): errno \(errno)") }
                            written += result
                        }
                    }
                    length += off_t(take)
                }
                pending.removeFirst(take)
            }
        }
        var index = 0
        var handle: FileHandle? = chunks.isEmpty ? nil : try FileHandle(forReadingFrom: chunks[0])
        try stream(.decode) { _ in
            while let current = handle {
                let data = try FileChunks.next(current, size: 1 << 20)  // MAC16
                if !data.isEmpty { return data }
                try current.close(); index += 1
                handle = index < chunks.count ? try FileHandle(forReadingFrom: chunks[index]) : nil
            }
            return Data()
        } output: { try flush($0, final: false) }
        try flush(Data(), final: true)
        guard ftruncate(descriptor, length) == 0, fsync(descriptor) == 0 else {
            throw ReleaseError.invalid("finish \(target.path): errno \(errno)")
        }
    }

    enum Direction { case encode, decode }

    #if canImport(Compression)
    private static func stream(_ direction: Direction,
                               input: (Int) throws -> Data, output: (Data) throws -> Void) throws {
        let operation = direction == .encode ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ReleaseError.invalid("compression init")
        }
        defer { compression_stream_destroy(stream) }
        let capacity = 1 << 20
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }
        var source = Data(), finished = false
        while true {
            if source.isEmpty && !finished {
                source = try input(capacity)
                if source.isEmpty { finished = true }
            }
            let flags = finished ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status: compression_status = try source.withUnsafeBytes { raw in
                stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(destination)
                stream.pointee.src_size = source.count
                stream.pointee.dst_ptr = destination
                stream.pointee.dst_size = capacity
                let status = compression_stream_process(stream, flags)
                guard status != COMPRESSION_STATUS_ERROR else { throw ReleaseError.verification("corrupt compressed data") }
                let consumed = source.count - stream.pointee.src_size
                source.removeFirst(consumed)
                return status
            }
            let produced = capacity - stream.pointee.dst_size
            if produced > 0 { try output(Data(bytes: destination, count: produced)) }
            if status == COMPRESSION_STATUS_END { return }
            if finished && source.isEmpty && produced == 0 && operation == COMPRESSION_STREAM_DECODE {
                throw ReleaseError.verification("truncated compressed data")
            }
        }
    }
    #else
    /// L05A: zlib's raw DEFLATE (no header: window bits -15), the format
    /// Apple's `COMPRESSION_ZLIB` reads and writes, so either platform
    /// inflates the other's chunks.
    private static func stream(_ direction: Direction,
                               input: (Int) throws -> Data, output: (Data) throws -> Void) throws {
        var stream = z_stream()
        let size = Int32(MemoryLayout<z_stream>.size)
        let initialized = direction == .encode
            ? deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, size)
            : inflateInit2_(&stream, -15, ZLIB_VERSION, size)
        guard initialized == Z_OK else { throw ReleaseError.invalid("compression init") }
        defer { if direction == .encode { deflateEnd(&stream) } else { inflateEnd(&stream) } }
        let capacity = 1 << 20
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }
        var source = Data(), finished = false
        while true {
            if source.isEmpty && !finished {
                source = try input(capacity)
                if source.isEmpty { finished = true }
            }
            let available = source.count
            let status: Int32 = try source.withUnsafeMutableBytes { raw in
                stream.next_in = raw.bindMemory(to: UInt8.self).baseAddress ?? destination
                stream.avail_in = UInt32(available)
                stream.next_out = destination
                stream.avail_out = UInt32(capacity)
                let status = direction == .encode
                    ? deflate(&stream, finished ? Z_FINISH : Z_NO_FLUSH)
                    : inflate(&stream, Z_NO_FLUSH)
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw ReleaseError.verification("corrupt compressed data")
                }
                return status
            }
            source.removeFirst(source.count - Int(stream.avail_in))
            let produced = capacity - Int(stream.avail_out)
            if produced > 0 { try output(Data(bytes: destination, count: produced)) }
            if status == Z_STREAM_END { return }
            if finished && source.isEmpty && produced == 0 && direction == .decode {
                throw ReleaseError.verification("truncated compressed data")
            }
        }
    }
    #endif
}
