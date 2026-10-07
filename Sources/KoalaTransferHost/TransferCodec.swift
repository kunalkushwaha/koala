import CryptoKit
import Foundation
import KoalaCore

public enum TransferError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidPath(String)
    case invalidEntry(String)
    case invalidFrame(String)
    case offset(expected: Int64, found: Int64)
    case budget(String)
    case checksum(String)
    case manifest(String)

    public var code: String {
        switch self {
        case .invalidPath: "TRANSFER_INVALID_PATH"
        case .invalidEntry: "TRANSFER_INVALID_ENTRY"
        case .invalidFrame: "TRANSFER_PROTOCOL"
        case .offset: "TRANSFER_OFFSET"
        case .budget: "TRANSFER_BUDGET"
        case .checksum: "TRANSFER_CHECKSUM"
        case .manifest: "TRANSFER_MANIFEST"
        }
    }

    public var description: String {
        switch self {
        case .invalidPath(let detail), .invalidEntry(let detail), .invalidFrame(let detail),
             .budget(let detail), .checksum(let detail), .manifest(let detail):
            "\(code): \(detail)"
        case .offset(let expected, let found): "\(code): expected \(expected), found \(found)"
        }
    }
}

/// Relative transfer paths: UTF-8 components with no empty, `.` or `..`
/// component, no NUL, control, DEL or backslash byte, no leading or
/// trailing `/`, bounded length.
public enum TransferPath {
    public static let maximumBytes = 4096

    public static func components(_ path: String) throws -> [String] {
        guard !path.isEmpty, path.utf8.count <= maximumBytes,
              !path.hasPrefix("/"), !path.hasSuffix("/"), isClean(path) else {
            throw TransferError.invalidPath(path)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 })
        else { throw TransferError.invalidPath(path) }
        return parts
    }

    /// No NUL, control character (tab and newline would make manifest lines
    /// ambiguous), DEL or backslash, matching the guest agent's boundary.
    static func isClean(_ text: String) -> Bool {
        !text.utf8.contains { $0 < 0x20 || $0 == 0x7f || $0 == UInt8(ascii: "\\") }
    }

    /// The key two paths collide under on a case-insensitive, normalizing
    /// filesystem such as default APFS.
    public static func collisionKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A symlink target must be relative and stay inside the transfer root
    /// when resolved from the link's directory.
    public static func validateLinkTarget(_ target: String, linkPath: String) throws {
        guard !target.isEmpty, target.utf8.count <= maximumBytes, !target.hasPrefix("/"),
              isClean(target) else {
            throw TransferError.invalidEntry("symlink target \(target)")
        }
        var depth = try components(linkPath).count - 1
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..":
                depth -= 1
                guard depth >= 0 else {
                    throw TransferError.invalidEntry("symlink escapes root \(linkPath)")
                }
            default: depth += 1
            }
        }
    }
}

public enum TransferEntryType: String, Codable, Sendable {
    case directory, regular, symlink
}

public struct TransferEntry: Codable, Equatable, Sendable {
    public let path: String
    public let type: TransferEntryType
    public let mode: Int
    public let size: Int64?
    public let sha256: String?
    public let target: String?

    public init(
        path: String, type: TransferEntryType, mode: Int, size: Int64? = nil,
        sha256: String? = nil, target: String? = nil
    ) {
        self.path = path; self.type = type; self.mode = mode
        self.size = size; self.sha256 = sha256; self.target = target
    }

    /// W04C: the empty path names the transfer root itself, which a
    /// single-file transfer sends as its only entry.
    public var isFileRoot: Bool { path.isEmpty }

    /// Structural validation independent of transfer state.
    public func validate(maxEntryBytes: Int64) throws {
        if isFileRoot {
            guard type == .regular else { throw TransferError.invalidPath("an empty path names a file root") }
        } else {
            _ = try TransferPath.components(path)
        }
        // Portable permission bits only: no setuid, setgid or sticky bits.
        guard (0...0o777).contains(mode) else { throw TransferError.invalidEntry("mode \(path)") }
        switch type {
        case .directory:
            guard size == nil, sha256 == nil, target == nil else {
                throw TransferError.invalidEntry("directory fields \(path)")
            }
        case .regular:
            guard let size, (0...maxEntryBytes).contains(size), target == nil,
                  let sha256, Self.isDigest(sha256) else {
                throw TransferError.invalidEntry("regular fields \(path)")
            }
        case .symlink:
            guard size == nil, sha256 == nil, let target, mode == 0o777 else {
                throw TransferError.invalidEntry("symlink fields \(path)")
            }
            try TransferPath.validateLinkTarget(target, linkPath: path)
        }
    }

    static func isDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:") && value.count == 71
            && value.dropFirst(7).allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// The canonical manifest line for this entry.
    var manifestLine: String {
        [type.rawValue, path, String(mode, radix: 8), size.map(String.init) ?? "-",
         sha256 ?? "-", target ?? "-"].joined(separator: "\t") + "\n"
    }
}

/// The final manifest binds every entry and the totals.
public enum TransferManifest {
    public static func digest(_ entries: [TransferEntry]) -> String {
        let sorted = entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var hasher = SHA256()
        for entry in sorted { hasher.update(data: Data(entry.manifestLine.utf8)) }
        let bytes = entries.compactMap(\.size).reduce(0, +)
        hasher.update(data: Data("total\t\(entries.count)\t\(bytes)\n".utf8))
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Metadata frames are strict JSON objects; content frames are binary.
public enum TransferFrame: Equatable, Sendable {
    case entry(TransferEntry)
    case content(transferOffset: Int64, entryOffset: Int64, bytes: Data)
    case manifest(digest: String, entries: Int64, bytes: Int64)
    /// Receiver acknowledgement of durably stored progress.
    case ack(bytes: Int64, entries: Int64)
    case manifestAck(digest: String)
    case query
    case error(code: String)

    public static let maximumContentBytes = 64 * 1024
    public static let maximumMetadataBytes = 64 * 1024

    public func encodedMetadata() throws -> Data? {
        let object: [String: Any]
        switch self {
        case .content: return nil
        case .entry(let entry):
            var value: [String: Any] = ["path": entry.path, "type": entry.type.rawValue,
                                        "mode": entry.mode]
            if let size = entry.size { value["size"] = size }
            if let sha256 = entry.sha256 { value["sha256"] = sha256 }
            if let target = entry.target { value["target"] = target }
            object = ["kind": "entry", "entry": value]
        case .manifest(let digest, let entries, let bytes):
            object = ["kind": "manifest", "digest": digest, "entries": entries, "bytes": bytes]
        case .ack(let bytes, let entries):
            object = ["kind": "ack", "bytes": bytes, "entries": entries]
        case .manifestAck(let digest): object = ["kind": "manifest-ack", "digest": digest]
        case .query: object = ["kind": "query"]
        case .error(let code): object = ["kind": "error", "code": code]
        }
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    public func encodedContent() -> Data? {
        guard case .content(let transferOffset, let entryOffset, let bytes) = self else {
            return nil
        }
        var data = Data(capacity: 16 + bytes.count)
        withUnsafeBytes(of: UInt64(transferOffset).bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(entryOffset).bigEndian) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }

    public static func decodeContent(_ data: Data) throws -> TransferFrame {
        guard data.count > 16, data.count <= 16 + maximumContentBytes else {
            throw TransferError.invalidFrame("content frame length \(data.count)")
        }
        func u64(_ range: Range<Int>) -> UInt64 {
            data[data.startIndex + range.lowerBound..<data.startIndex + range.upperBound]
                .reduce(0) { $0 << 8 | UInt64($1) }
        }
        let transferOffset = u64(0..<8), entryOffset = u64(8..<16)
        guard transferOffset <= UInt64(Int64.max), entryOffset <= UInt64(Int64.max) else {
            throw TransferError.invalidFrame("content offset")
        }
        return .content(
            transferOffset: Int64(transferOffset), entryOffset: Int64(entryOffset),
            bytes: Data(data.dropFirst(16)))
    }

    public static func decodeMetadata(_ data: Data) throws -> TransferFrame {
        guard data.count <= maximumMetadataBytes,
              let object = try? BoundedJSON.object(data) as? [String: Any],
              let kind = object["kind"] as? String else {
            throw TransferError.invalidFrame("metadata JSON")
        }
        func keys(_ allowed: Set<String>) throws {
            guard Set(object.keys) == allowed else {
                throw TransferError.invalidFrame("metadata keys for \(kind)")
            }
        }
        func integer(_ key: String) throws -> Int64 {
            guard let number = object[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = Int64(exactly: number.doubleValue), value >= 0,
                  number.doubleValue == Double(value) else {
                throw TransferError.invalidFrame("\(kind).\(key)")
            }
            return value
        }
        func string(_ key: String) throws -> String {
            guard let value = object[key] as? String else {
                throw TransferError.invalidFrame("\(kind).\(key)")
            }
            return value
        }
        switch kind {
        case "entry":
            try keys(["kind", "entry"])
            guard let value = object["entry"] as? [String: Any],
                  let path = value["path"] as? String,
                  let type = (value["type"] as? String).flatMap(TransferEntryType.init),
                  let modeNumber = value["mode"] as? NSNumber,
                  CFGetTypeID(modeNumber) != CFBooleanGetTypeID() else {
                throw TransferError.invalidFrame("entry fields")
            }
            let allowed: Set<String> = switch type {
            case .directory: ["path", "type", "mode"]
            case .regular: ["path", "type", "mode", "size", "sha256"]
            case .symlink: ["path", "type", "mode", "target"]
            }
            guard Set(value.keys) == allowed else {
                throw TransferError.invalidFrame("entry keys for \(type.rawValue)")
            }
            var size: Int64?
            if let number = value["size"] {
                guard let number = number as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let exact = Int64(exactly: number.doubleValue),
                      Double(exact) == number.doubleValue else {
                    throw TransferError.invalidFrame("entry size")
                }
                size = exact
            }
            guard Double(modeNumber.intValue) == modeNumber.doubleValue else {
                throw TransferError.invalidFrame("entry mode")
            }
            return .entry(TransferEntry(
                path: path, type: type, mode: modeNumber.intValue, size: size,
                sha256: value["sha256"] as? String, target: value["target"] as? String))
        case "manifest":
            try keys(["kind", "digest", "entries", "bytes"])
            return .manifest(
                digest: try string("digest"), entries: try integer("entries"),
                bytes: try integer("bytes"))
        case "ack":
            try keys(["kind", "bytes", "entries"])
            return .ack(bytes: try integer("bytes"), entries: try integer("entries"))
        case "manifest-ack":
            try keys(["kind", "digest"])
            return .manifestAck(digest: try string("digest"))
        case "query":
            try keys(["kind"])
            return .query
        case "error":
            try keys(["kind", "code"])
            return .error(code: try string("code"))
        default:
            throw TransferError.invalidFrame("metadata kind \(kind)")
        }
    }
}

/// The reference receiver: it accepts entries in parent-first order, content
/// only at the next contiguous offset, verifies each file's size and digest,
/// enforces budgets, and accepts the manifest only when it matches what was
/// received. The guest agent implements the same rules.
public struct TransferReceiver: Sendable {
    public let limits: (maxEntries: Int64, maxTotalBytes: Int64, maxEntryBytes: Int64)
    public private(set) var entries: [TransferEntry] = []
    public private(set) var transferOffset: Int64 = 0
    private var collisionKeys: Set<String> = []
    private var directories: Set<String> = []
    private var current: (entry: TransferEntry, received: Int64, hasher: SHA256)?
    public private(set) var manifestDigest: String?

    public init(maxEntries: Int64, maxTotalBytes: Int64, maxEntryBytes: Int64) {
        limits = (maxEntries, maxTotalBytes, maxEntryBytes)
    }

    public var completedEntries: Int64 { Int64(entries.count) - (current == nil ? 0 : 1) }

    /// The regular file currently receiving content, if any.
    public var openEntry: (path: String, received: Int64)? {
        current.map { ($0.entry.path, $0.received) }
    }

    public mutating func accept(_ frame: TransferFrame) throws {
        guard manifestDigest == nil else { throw TransferError.invalidFrame("frame after manifest") }
        switch frame {
        case .entry(let entry): try open(entry)
        case .content(let transferOffset, let entryOffset, let bytes):
            try content(transferOffset: transferOffset, entryOffset: entryOffset, bytes: bytes)
        case .manifest(let digest, let count, let bytes): try finish(digest, count, bytes)
        case .ack, .manifestAck, .query, .error:
            throw TransferError.invalidFrame("receiver-bound control frame")
        }
    }

    private mutating func open(_ entry: TransferEntry) throws {
        guard current == nil else { throw TransferError.invalidFrame("entry before content end") }
        // A file root is the first and only entry (W04C).
        guard entries.first?.isFileRoot != true, !entry.isFileRoot || entries.isEmpty else {
            throw TransferError.invalidPath("a file root is the only entry")
        }
        try entry.validate(maxEntryBytes: limits.maxEntryBytes)
        guard Int64(entries.count) < limits.maxEntries else {
            throw TransferError.budget("entry count")
        }
        let key = TransferPath.collisionKey(entry.path)
        guard collisionKeys.insert(key).inserted else {
            throw TransferError.invalidEntry("duplicate or colliding path \(entry.path)")
        }
        let parts = entry.isFileRoot ? [] : try TransferPath.components(entry.path)
        if parts.count > 1 {
            let parent = TransferPath.collisionKey(parts.dropLast().joined(separator: "/"))
            guard directories.contains(parent) else {
                throw TransferError.invalidEntry("parent not declared \(entry.path)")
            }
        }
        if entry.type == .directory { directories.insert(key) }
        entries.append(entry)
        if entry.type == .regular {
            guard let size = entry.size, transferOffset + size <= limits.maxTotalBytes else {
                throw TransferError.budget("total bytes")
            }
            if size == 0 {
                try verify(entry, hasher: SHA256())
            } else {
                current = (entry, 0, SHA256())
            }
        }
    }

    private mutating func content(
        transferOffset offset: Int64, entryOffset: Int64, bytes: Data
    ) throws {
        guard var open = current else { throw TransferError.invalidFrame("content without entry") }
        guard offset == transferOffset else {
            throw TransferError.offset(expected: transferOffset, found: offset)
        }
        guard entryOffset == open.received else {
            throw TransferError.offset(expected: open.received, found: entryOffset)
        }
        guard !bytes.isEmpty, bytes.count <= TransferFrame.maximumContentBytes,
              let size = open.entry.size, open.received + Int64(bytes.count) <= size else {
            throw TransferError.checksum("content exceeds declared size \(open.entry.path)")
        }
        open.hasher.update(data: bytes)
        open.received += Int64(bytes.count)
        transferOffset += Int64(bytes.count)
        if open.received == size {
            current = nil
            try verify(open.entry, hasher: open.hasher)
        } else {
            current = open
        }
    }

    private func verify(_ entry: TransferEntry, hasher: SHA256) throws {
        let digest = "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == entry.sha256 else { throw TransferError.checksum(entry.path) }
    }

    private mutating func finish(_ digest: String, _ count: Int64, _ bytes: Int64) throws {
        guard current == nil else { throw TransferError.manifest("truncated entry") }
        guard count == Int64(entries.count), bytes == transferOffset,
              digest == TransferManifest.digest(entries) else {
            throw TransferError.manifest("manifest does not match received entries")
        }
        manifestDigest = digest
    }
}
