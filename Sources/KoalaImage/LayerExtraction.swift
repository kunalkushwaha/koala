import ContainerizationArchive
import ContainerizationEXT4
import Crypto
import KoalaSystem
import Foundation
import KoalaCore
import zlib
import SystemPackage

public struct ExtractionLimits: Codable, Equatable, Sendable {
    public let maximumExpandedBytes: Int64
    public let maximumEntries: Int
    public let maximumPathBytes: Int
    public let maximumXattrBytesPerEntry: Int
    public let maximumXattrBytes: Int64
    public let maximumLayers: Int
    public let timeoutSeconds: Int

    public init(
        maximumExpandedBytes: Int64 = 32 * 1024 * 1024 * 1024,
        maximumEntries: Int = 1_000_000, maximumPathBytes: Int = 4096,
        maximumXattrBytesPerEntry: Int = 64 * 1024,
        maximumXattrBytes: Int64 = 256 * 1024 * 1024,
        maximumLayers: Int = 96,
        timeoutSeconds: Int = 600
    ) {
        self.maximumExpandedBytes = maximumExpandedBytes
        self.maximumEntries = maximumEntries; self.maximumPathBytes = maximumPathBytes
        self.maximumXattrBytesPerEntry = maximumXattrBytesPerEntry
        self.maximumXattrBytes = maximumXattrBytes; self.maximumLayers = maximumLayers
        self.timeoutSeconds = timeoutSeconds
    }
}

public enum LayerCompression: String, Codable, Sendable {
    case none, gzip

    public static func mediaType(_ value: String) throws -> LayerCompression {
        if value == "application/vnd.oci.image.layer.v1.tar"
            || value == "application/vnd.docker.image.rootfs.diff.tar" { return .none }
        if value.hasPrefix("application/vnd.oci.image.layer.v1.tar+gzip")
            || value == "application/vnd.docker.image.rootfs.diff.tar.gzip" { return .gzip }
        throw ImageError.unsupportedMediaType(value)
    }
}

public struct ExtractionLayer: Codable, Equatable, Sendable {
    public let descriptor: OCIDescriptor
    public let diffID: String
    public let inputDescriptor: Int32
    public let scratchDescriptor: Int32

    public init(
        descriptor: OCIDescriptor, diffID: String,
        inputDescriptor: Int32, scratchDescriptor: Int32
    ) {
        self.descriptor = descriptor; self.diffID = diffID
        self.inputDescriptor = inputDescriptor; self.scratchDescriptor = scratchDescriptor
    }
}

public struct ExtractionPlan: Codable, Equatable, Sendable {
    public let layers: [ExtractionLayer]
    public let outputDescriptor: Int32
    public let outputBytes: Int64
    public let limits: ExtractionLimits

    public init(
        layers: [ExtractionLayer], outputDescriptor: Int32 = 4,
        outputBytes: Int64, limits: ExtractionLimits = ExtractionLimits()
    ) {
        self.layers = layers; self.outputDescriptor = outputDescriptor
        self.outputBytes = outputBytes; self.limits = limits
    }
}

public struct ExtractionReport: Codable, Equatable, Sendable {
    public let expandedBytes: Int64
    public let entries: Int
    public let xattrBytes: Int64
    public let layerDiffIDs: [String]
    /// W10A: the image's `/etc/passwd` and `/etc/group`, for named users.
    public let users: ImageUserFiles?
}

/// W10A: `/etc/passwd` and `/etc/group` after all layers. Each is nil when
/// the image has none, a layer removed it, it is not a regular file (a
/// symlink, hardlink or directory), it exceeds `maximumBytes`, or it is not
/// UTF-8 without NUL. Never truncated.
public struct ImageUserFiles: Codable, Equatable, Sendable {
    public static let maximumBytes = 64 * 1024
    public let passwd: String?
    public let group: String?

    public init(passwd: String?, group: String?) {
        self.passwd = passwd; self.group = group
    }
}

/// Applies each layer's entries to the image's passwd and group with OCI
/// layer rules: a later file replaces, a whiteout removes, an opaque `etc`
/// hides lower layers, and an `etc` that is not a directory removes both.
struct UserFileTracker {
    private var passwd: String?
    private var group: String?
    // This layer's changes: nil = untouched, .some(nil) = unavailable.
    private var layerPasswd: String??
    private var layerGroup: String??
    private var hidesLower = false
    private var removesPasswd = false
    private var removesGroup = false

    var files: ImageUserFiles? {
        passwd == nil && group == nil ? nil : ImageUserFiles(passwd: passwd, group: group)
    }

    mutating func beginLayer() {
        layerPasswd = nil; layerGroup = nil
        hidesLower = false; removesPasswd = false; removesGroup = false
    }

    /// `content` reads the entry's data; it is called only for a regular
    /// file at `etc/passwd` or `etc/group` within the size limit.
    mutating func observe(
        path: String, isDirectory: Bool, isPlainFile: Bool, size: Int64,
        content: () -> Data?
    ) {
        switch path {
        case "etc":
            if !isDirectory { hidesLower = true; layerPasswd = .some(nil); layerGroup = .some(nil) }
        case ".wh.etc", "etc/.wh..wh..opq": hidesLower = true
        case "etc/.wh.passwd": removesPasswd = true
        case "etc/.wh.group": removesGroup = true
        case "etc/passwd", "etc/group":
            var value: String?
            if isPlainFile, (0...Int64(ImageUserFiles.maximumBytes)).contains(size),
               let data = content(), data.count == size, !data.contains(0) {
                value = String(data: data, encoding: .utf8)
            }
            if path == "etc/passwd" { layerPasswd = .some(value) } else { layerGroup = .some(value) }
        default: break
        }
    }

    mutating func endLayer() {
        if hidesLower { passwd = nil; group = nil }
        if removesPasswd { passwd = nil }
        if removesGroup { group = nil }
        if let layerPasswd { passwd = layerPasswd }
        if let layerGroup { group = layerGroup }
    }
}

public enum LayerExtractor {
    public static func inspect(_ plan: ExtractionPlan) async throws -> ExtractionReport {
        guard !plan.layers.isEmpty, plan.layers.count <= plan.limits.maximumLayers else {
            throw ImageError.tooManyLayers
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(plan.limits.timeoutSeconds))
        var expanded: Int64 = 0, xattrs: Int64 = 0, entries = 0
        // L10E: what the layers' scratch files hold: each whole decompressed
        // stream (data after a tar's end counts too), against the same budget.
        var streamed: Int64 = 0
        var diffIDs: [String] = []
        var users = UserFileTracker()
        for layer in plan.layers {
            try check(deadline)
            let observed = try hash(descriptor: layer.inputDescriptor)
            guard observed.bytes == layer.descriptor.size else {
                throw ImageError.sizeMismatch(expected: layer.descriptor.size, actual: observed.bytes)
            }
            guard observed.digest == layer.descriptor.digest else {
                throw ImageError.digestMismatch(
                    expected: layer.descriptor.digest, actual: observed.digest)
            }
            guard ftruncate(layer.scratchDescriptor, 0) == 0,
                  lseek(layer.scratchDescriptor, 0, SEEK_SET) >= 0,
                  lseek(layer.inputDescriptor, 0, SEEK_SET) >= 0 else {
                throw ImageError.filesystem("prepare layer descriptors")
            }
            let compression = try LayerCompression.mediaType(layer.descriptor.mediaType)
            let expandedLayer = try expand(
                input: layer.inputDescriptor, output: layer.scratchDescriptor,
                compression: compression,
                maximumBytes: plan.limits.maximumExpandedBytes - streamed,
                deadline: deadline)
            streamed = try checkedAdd(streamed, expandedLayer.bytes)
            guard expandedLayer.digest == layer.diffID else {
                throw ImageError.diffIDMismatch(
                    expected: layer.diffID, actual: expandedLayer.digest)
            }
            let totals = try validateArchive(
                descriptor: layer.scratchDescriptor, limits: plan.limits,
                remainingBytes: plan.limits.maximumExpandedBytes - expanded,
                remainingEntries: plan.limits.maximumEntries - entries,
                remainingXattrs: plan.limits.maximumXattrBytes - xattrs,
                deadline: deadline, users: &users)
            expanded = try checkedAdd(expanded, totals.bytes)
            xattrs = try checkedAdd(xattrs, totals.xattrs)
            entries += totals.entries
            diffIDs.append(expandedLayer.digest)
        }

        return ExtractionReport(
            expandedBytes: expanded, entries: entries,
            xattrBytes: xattrs, layerDiffIDs: diffIDs, users: users.files)
    }

    public static func build(_ plan: ExtractionPlan) async throws -> ExtractionReport {
        let report = try await inspect(plan)
        guard plan.outputBytes >= 128 * 1024 * 1024,
              plan.outputBytes <= 40 * 1024 * 1024 * 1024,
              plan.outputBytes % 4096 == 0 else {
            throw ImageError.extractionRejected("invalid ext4 capacity")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(plan.limits.timeoutSeconds))
        try await buildEXT4(plan: plan, deadline: deadline)
        return report
    }

    public static func validateArchiveForTesting(
        url: URL, limits: ExtractionLimits = ExtractionLimits()
    ) throws -> ExtractionReport {
        try validateLayersForTesting(urls: [url], limits: limits)
    }

    /// Uncompressed layer archives, in order, as `inspect` validates them.
    public static func validateLayersForTesting(
        urls: [URL], limits: ExtractionLimits = ExtractionLimits()
    ) throws -> ExtractionReport {
        let deadline = ContinuousClock.now.advanced(by: .seconds(limits.timeoutSeconds))
        var bytes: Int64 = 0, entries = 0, xattrs: Int64 = 0
        var users = UserFileTracker()
        for url in urls {
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard descriptor >= 0 else { throw ImageError.filesystem("open test archive") }
            defer { close(descriptor) }
            let totals = try validateArchive(
                descriptor: descriptor, limits: limits,
                remainingBytes: limits.maximumExpandedBytes - bytes,
                remainingEntries: limits.maximumEntries - entries,
                remainingXattrs: limits.maximumXattrBytes - xattrs, deadline: deadline,
                users: &users)
            bytes += totals.bytes; entries += totals.entries; xattrs += totals.xattrs
        }
        return ExtractionReport(
            expandedBytes: bytes, entries: entries,
            xattrBytes: xattrs, layerDiffIDs: [], users: users.files)
    }

    private static func validateArchive(
        descriptor: Int32, limits: ExtractionLimits, remainingBytes: Int64,
        remainingEntries: Int, remainingXattrs: Int64,
        deadline: ContinuousClock.Instant, users: inout UserFileTracker
    ) throws -> (bytes: Int64, entries: Int, xattrs: Int64) {
        guard lseek(descriptor, 0, SEEK_SET) >= 0 else {
            throw ImageError.filesystem("rewind layer")
        }
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw ImageError.filesystem("duplicate layer") }
        let handle = FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, fileHandle: handle)
        var seen = Set<String>(), bytes: Int64 = 0, xattrs: Int64 = 0, entries = 0
        users.beginLayer()
        for (entry, stream) in reader.makeStreamingIterator() {
            try check(deadline)
            guard let raw = entry.path else { throw ImageError.extractionRejected("entry path missing") }
            let candidate = entry.fileType == .directory && raw.hasSuffix("/")
                ? String(raw.dropLast()) : raw
            let path = try normalizedPath(candidate, maximumBytes: limits.maximumPathBytes)
            if path == "." { continue }
            guard seen.insert(path).inserted else {
                throw ImageError.extractionRejected("duplicate entry path")
            }
            entries += 1
            guard entries <= remainingEntries else { throw ImageError.expansionLimit }
            let base = path.split(separator: "/").last.map(String.init) ?? ""
            if base.hasPrefix(".wh.") {
                guard entry.fileType == .regular, (entry.size ?? 0) == 0,
                      entry.hardlink == nil, entry.symlinkTarget == nil,
                      base == ".wh..wh..opq" || base.count > 4 else {
                    throw ImageError.extractionRejected("malformed whiteout")
                }
            } else if let hardlink = entry.hardlink {
                guard (entry.size ?? 0) == 0, entry.symlinkTarget == nil else {
                    throw ImageError.extractionRejected("malformed hardlink")
                }
                _ = try normalizedPath(hardlink, maximumBytes: limits.maximumPathBytes)
            } else {
                switch entry.fileType {
                case .regular:
                    guard let size = entry.size, size >= 0 else {
                        throw ImageError.extractionRejected("regular file size missing")
                    }
                    bytes = try checkedAdd(bytes, size)
                    guard bytes <= remainingBytes else { throw ImageError.expansionLimit }
                case .directory, .symbolicLink: break
                default: throw ImageError.extractionRejected("special files are unsupported")
                }
            }
            if let symlink = entry.symlinkTarget {
                guard !symlink.utf8.contains(0), symlink.utf8.count <= limits.maximumPathBytes else {
                    throw ImageError.extractionRejected("invalid symlink target")
                }
            }
            var entryXattrs = 0
            for (name, value) in entry.xattrs {
                guard ["security.", "user.", "trusted.", "system."]
                    .contains(where: { name.hasPrefix($0) }) else {
                    throw ImageError.extractionRejected("unsupported xattr namespace")
                }
                entryXattrs += name.utf8.count + value.count
            }
            guard entryXattrs <= limits.maximumXattrBytesPerEntry else {
                throw ImageError.expansionLimit
            }
            xattrs = try checkedAdd(xattrs, Int64(entryXattrs))
            guard xattrs <= remainingXattrs else { throw ImageError.expansionLimit }
            let plain = entry.fileType == .regular && entry.hardlink == nil && entry.symlinkTarget == nil
            users.observe(
                path: path, isDirectory: entry.fileType == .directory, isPlainFile: plain,
                size: entry.size ?? -1, content: { Self.readEntry(stream, size: Int(entry.size ?? 0)) })
        }
        try reader.throwIfStreamFailed()
        users.endLayer()
        return (bytes, entries, xattrs)
    }

    /// Reads exactly `size` bytes of the current entry, or nil.
    private static func readEntry(_ stream: ArchiveEntryReader, size: Int) -> Data? {
        var data = Data(capacity: size), buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < size {
            let amount = buffer.withUnsafeMutableBufferPointer {
                stream.read($0.baseAddress!, maxLength: min($0.count, size - data.count))
            }
            guard amount > 0 else { return nil }
            data.append(contentsOf: buffer[0..<amount])
        }
        return data
    }

    private static func buildEXT4(
        plan: ExtractionPlan, deadline: ContinuousClock.Instant
    ) async throws {
        guard ftruncate(plan.outputDescriptor, 0) == 0,
              lseek(plan.outputDescriptor, 0, SEEK_SET) >= 0 else {
            throw ImageError.filesystem("prepare ext4 output")
        }
        let formatter = try EXT4.Formatter(
            FilePath("/dev/fd/\(plan.outputDescriptor)"),
            minDiskSize: UInt64(plan.outputBytes), journal: nil)
        FaultPoints.hit("extractor.unpacking")
        do {
            for layer in plan.layers {
                try check(deadline)
                guard lseek(layer.scratchDescriptor, 0, SEEK_SET) >= 0 else {
                    throw ImageError.filesystem("rewind validated layer")
                }
                let duplicate = dup(layer.scratchDescriptor)
                guard duplicate >= 0 else { throw ImageError.filesystem("duplicate validated layer") }
                let reader = try ArchiveReader(
                    format: .paxRestricted, filter: .none,
                    fileHandle: FileHandle(fileDescriptor: duplicate, closeOnDealloc: true))
                try await formatter.unpack(reader: reader)
            }
            FaultPoints.hit("extractor.unpacked")
            try formatter.close()
            guard fsync(plan.outputDescriptor) == 0 else {
                throw ImageError.filesystem("synchronize ext4")
            }
        } catch {
            try? formatter.close()
            throw error
        }
    }

    private static func normalizedPath(_ raw: String, maximumBytes: Int) throws -> String {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.utf8.contains(0),
              raw.utf8.count <= maximumBytes else {
            throw ImageError.extractionRejected("invalid archive path")
        }
        var values: [Substring] = []
        for component in raw.split(separator: "/", omittingEmptySubsequences: false) {
            if component == "." && values.isEmpty { continue }
            guard !component.isEmpty, component != ".", component != ".." else {
                throw ImageError.extractionRejected("archive path traversal")
            }
            values.append(component)
        }
        return values.isEmpty ? "." : values.joined(separator: "/")
    }

    private static func expand(
        input: Int32, output: Int32, compression: LayerCompression, maximumBytes: Int64,
        deadline: ContinuousClock.Instant
    ) throws -> (digest: String, bytes: Int64) {
        switch compression {
        case .none:
            return try copyAndHash(
                input: input, output: output, maximumBytes: maximumBytes, deadline: deadline)
        case .gzip:
            return try inflateAndHash(
                input: input, output: output, maximumBytes: maximumBytes, deadline: deadline)
        }
    }

    private static func copyAndHash(
        input: Int32, output: Int32, maximumBytes: Int64,
        deadline: ContinuousClock.Instant
    ) throws -> (String, Int64) {
        var hash = SHA256(), count: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            try check(deadline)
            let amount = read(input, &buffer, buffer.count)
            if amount == 0 { break }
            guard amount > 0 else { throw ImageError.extractionRejected("read layer") }
            count = try checkedAdd(count, Int64(amount))
            guard count <= maximumBytes else { throw ImageError.expansionLimit }
            let data = Data(buffer[0..<amount]); hash.update(data: data)
            try writeAll(data, to: output)
        }
        guard fsync(output) == 0, lseek(output, 0, SEEK_SET) >= 0 else {
            throw ImageError.filesystem("synchronize expanded layer")
        }
        return ("sha256:" + hash.finalize().hex, count)
    }

    private static func inflateAndHash(
        input: Int32, output: Int32, maximumBytes: Int64,
        deadline: ContinuousClock.Instant
    ) throws -> (String, Int64) {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ImageError.extractionRejected("initialize gzip")
        }
        defer { inflateEnd(&stream) }
        var inputBuffer = [UInt8](repeating: 0, count: 128 * 1024)
        var outputBuffer = [UInt8](repeating: 0, count: 128 * 1024)
        let outputCapacity = outputBuffer.count
        var hash = SHA256(), count: Int64 = 0, finished = false
        while !finished {
            try check(deadline)
            let amount = read(input, &inputBuffer, inputBuffer.count)
            guard amount >= 0 else { throw ImageError.extractionRejected("read gzip") }
            stream.avail_in = uInt(amount)
            try inputBuffer.withUnsafeMutableBytes { inputBytes in
                stream.next_in = inputBytes.bindMemory(to: Bytef.self).baseAddress
                repeat {
                    let result: Int32 = outputBuffer.withUnsafeMutableBytes { outputBytes in
                        stream.next_out = outputBytes.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(outputCapacity)
                        return inflate(&stream, amount == 0 ? Z_FINISH : Z_NO_FLUSH)
                    }
                    guard result == Z_OK || result == Z_STREAM_END || (amount == 0 && result == Z_BUF_ERROR) else {
                        throw ImageError.extractionRejected("invalid gzip stream")
                    }
                    let produced = outputCapacity - Int(stream.avail_out)
                    if produced > 0 {
                        count = try checkedAdd(count, Int64(produced))
                        guard count <= maximumBytes else { throw ImageError.expansionLimit }
                        let data = Data(outputBuffer[0..<produced]); hash.update(data: data)
                        try writeAll(data, to: output)
                    }
                    if result == Z_STREAM_END {
                        finished = true
                        break
                    }
                } while stream.avail_in > 0 || (amount == 0 && !finished && stream.avail_out == 0)
            }
            if amount == 0 && !finished { throw ImageError.extractionRejected("truncated gzip stream") }
        }
        var trailing: UInt8 = 0
        guard stream.avail_in == 0, read(input, &trailing, 1) == 0 else {
            throw ImageError.extractionRejected("trailing gzip data")
        }
        guard fsync(output) == 0, lseek(output, 0, SEEK_SET) >= 0 else {
            throw ImageError.filesystem("synchronize expanded layer")
        }
        return ("sha256:" + hash.finalize().hex, count)
    }

    private static func hash(descriptor: Int32) throws -> (digest: String, bytes: Int64) {
        guard lseek(descriptor, 0, SEEK_SET) >= 0 else { throw ImageError.filesystem("rewind content") }
        var hash = SHA256(), count: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            let amount = read(descriptor, &buffer, buffer.count)
            if amount == 0 { break }
            guard amount > 0 else { throw ImageError.filesystem("read content") }
            let data = Data(buffer[0..<amount]); hash.update(data: data); count += Int64(amount)
        }
        return ("sha256:" + hash.finalize().hex, count)
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let amount = write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard amount > 0 else { throw ImageError.filesystem("write expanded layer") }
                offset += amount
            }
        }
    }

    private static func checkedAdd(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow, value >= 0 else { throw ImageError.expansionLimit }
        return value
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ImageError.preparationTimeout }
    }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
