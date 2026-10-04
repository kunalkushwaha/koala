import Darwin
import Foundation
import KoalaCore

/// Where a secret value goes in the guest.
public enum GuestSecretTarget: Equatable, Sendable {
    case file(destination: String)
    case environment(variable: String)
}

/// A secret reference from the spec: names and targets only, never values.
public struct GuestSecretReference: Equatable, Sendable {
    public let name: String
    public let target: GuestSecretTarget

    public init(name: String, target: GuestSecretTarget) {
        self.name = name; self.target = target
    }
}

/// Resolved secret values held only in memory. Buffers are locked where
/// possible and zeroed on `clear()` and deinit. Neither the description nor
/// equality ever includes values.
public final class GuestSecretMaterial: @unchecked Sendable, CustomStringConvertible {
    public let references: [GuestSecretReference]
    private let lock = NSLock()
    private var values: [UnsafeMutableRawBufferPointer]

    /// Copies `values` (one per reference); callers zero their own copies.
    public init(_ entries: [(GuestSecretReference, [UInt8])]) {
        references = entries.map(\.0)
        values = entries.map { entry in
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: max(entry.1.count, 1), alignment: 16)
            _ = mlock(buffer.baseAddress, buffer.count)
            buffer.copyBytes(from: entry.1)
            return UnsafeMutableRawBufferPointer(rebasing: buffer[0..<entry.1.count])
        }
    }

    deinit { clear() }

    public var isEmpty: Bool { references.isEmpty }
    public var count: Int { references.count }

    /// Calls `body` with the value at `index`; the bytes must not escape.
    /// A cleared value is empty, which every consumer rejects.
    public func withValue<T>(at index: Int, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        try lock.withLock {
            guard values.indices.contains(index) else { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
            return try body(UnsafeRawBufferPointer(values[index]))
        }
    }

    /// Zeroes and releases every value. Idempotent.
    public func clear() {
        lock.withLock {
            for value in values {
                if let base = value.baseAddress {
                    memset_s(base, value.count, 0, value.count)
                    _ = munlock(base, max(value.count, 1))
                }
                value.deallocate()
            }
            values = []
        }
    }

    public var description: String { "GuestSecretMaterial(\(references.count) entries)" }
}

/// Delivers resolved secrets into a booted guest before readiness (W06B2).
public protocol GuestSecretDelivering: Sendable {
    /// Errors carry fixed reasons only, never secret bytes.
    func deliverSecrets(_ material: GuestSecretMaterial) async throws
    /// Forgets environment values held for executions.
    func clearSecrets() async
    /// Called before boot when a file secret targets `/run/secrets`, so the
    /// guest gets a private tmpfs there without granting mount authority to
    /// any guest helper.
    func requireSecretDirectory() async
}

extension GuestSecretMaterial {
    /// Whether any file secret lives under the default `/run/secrets` tmpfs.
    public var needsSecretDirectory: Bool {
        references.contains {
            if case .file(let destination) = $0.target { return destination.hasPrefix("/run/secrets/") }
            return false
        }
    }
}

extension GuestSecretRules {
    /// An environment value must be UTF-8 text without NUL.
    public static func validEnvironmentValue(_ bytes: UnsafeRawBufferPointer) -> Bool {
        !bytes.contains(0) && String(validating: bytes, as: UTF8.self) != nil
    }
}

/// The run a bundle was resolved for; a worker accepts only its own.
public struct GuestSecretBinding: Equatable, Sendable {
    public let vmID: String
    public let runID: String
    public let specGeneration: UInt64

    public init(vmID: String, runID: String, specGeneration: UInt64) {
        self.vmID = vmID; self.runID = runID; self.specGeneration = specGeneration
    }
}

public enum GuestSecretBundleError: Error, Equatable, Sendable {
    /// Fixed reasons only: an error never carries bytes of the bundle.
    case invalid(String)
}

/// The strict, bounded `secret-input` wire format (docs/tasks/W06B1.md).
public enum GuestSecretBundleCodec {
    static let magic: [UInt8] = Array("KSB1".utf8)
    public static let maximumBytes = 2_359_296 // 2.25 MiB

    public static func encode(_ material: GuestSecretMaterial,
                              binding: GuestSecretBinding) throws -> [UInt8] {
        guard material.count <= GuestSecretRules.maximumEntries else {
            throw GuestSecretBundleError.invalid("entry count")
        }
        var out = magic
        try appendString(binding.vmID, to: &out)
        try appendString(binding.runID, to: &out)
        appendInteger(binding.specGeneration, bytes: 8, to: &out)
        appendInteger(UInt64(material.count), bytes: 2, to: &out)
        for (index, reference) in material.references.enumerated() {
            switch reference.target {
            case .file(let destination):
                out.append(1); try appendString(reference.name, to: &out)
                try appendString(destination, to: &out)
            case .environment(let variable):
                out.append(2); try appendString(reference.name, to: &out)
                try appendString(variable, to: &out)
            }
            try material.withValue(at: index) { value in
                guard (1...GuestSecretRules.maximumValueBytes).contains(value.count) else {
                    throw GuestSecretBundleError.invalid("value size")
                }
                appendInteger(UInt64(value.count), bytes: 4, to: &out)
                out.append(contentsOf: value)
            }
        }
        guard out.count <= maximumBytes else { throw GuestSecretBundleError.invalid("bundle size") }
        return out
    }

    public static func decode(_ bytes: [UInt8]) throws -> (GuestSecretBinding, GuestSecretMaterial) {
        guard bytes.count <= maximumBytes, bytes.starts(with: magic) else {
            throw GuestSecretBundleError.invalid("header")
        }
        var reader = Reader(bytes: bytes, offset: magic.count)
        let binding = GuestSecretBinding(
            vmID: try reader.string(), runID: try reader.string(),
            specGeneration: try reader.integer(8))
        let count = Int(try reader.integer(2))
        guard count <= GuestSecretRules.maximumEntries else {
            throw GuestSecretBundleError.invalid("entry count")
        }
        var entries: [(GuestSecretReference, [UInt8])] = []
        defer { for index in entries.indices { zero(&entries[index].1) } }
        var destinations = Set<String>(), variables = Set<String>()
        for _ in 0..<count {
            let mode = try reader.integer(1)
            let name = try reader.string()
            let target = try reader.string()
            guard GuestSecretRules.validName(name) else { throw GuestSecretBundleError.invalid("name") }
            let reference: GuestSecretReference
            switch mode {
            case 1:
                guard GuestSecretRules.validDestination(target), destinations.insert(target).inserted
                else { throw GuestSecretBundleError.invalid("destination") }
                reference = GuestSecretReference(name: name, target: .file(destination: target))
            case 2:
                guard GuestSecretRules.validVariable(target), variables.insert(target).inserted
                else { throw GuestSecretBundleError.invalid("variable") }
                reference = GuestSecretReference(name: name, target: .environment(variable: target))
            default:
                throw GuestSecretBundleError.invalid("mode")
            }
            let length = Int(try reader.integer(4))
            guard (1...GuestSecretRules.maximumValueBytes).contains(length) else {
                throw GuestSecretBundleError.invalid("value size")
            }
            let value = try reader.bytes(length)
            entries.append((reference, value))
            if case .environment = reference.target,
               !value.withUnsafeBytes(GuestSecretRules.validEnvironmentValue) {
                throw GuestSecretBundleError.invalid("environment value")
            }
        }
        guard reader.offset == bytes.count else { throw GuestSecretBundleError.invalid("trailing bytes") }
        return (binding, GuestSecretMaterial(entries))
    }

    /// Overwrites a buffer that held secret bytes.
    public static func zero(_ buffer: inout [UInt8]) {
        buffer.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
        }
    }

    private static func appendString(_ value: String, to out: inout [UInt8]) throws {
        let bytes = Array(value.utf8)
        guard bytes.count <= Int(UInt16.max) else { throw GuestSecretBundleError.invalid("field size") }
        appendInteger(UInt64(bytes.count), bytes: 2, to: &out)
        out.append(contentsOf: bytes)
    }

    private static func appendInteger(_ value: UInt64, bytes: Int, to out: inout [UInt8]) {
        for shift in stride(from: (bytes - 1) * 8, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset: Int

        mutating func bytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, bytes.count - offset >= count else {
                throw GuestSecretBundleError.invalid("truncated")
            }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func integer(_ count: Int) throws -> UInt64 {
            try bytes(count).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }

        mutating func string() throws -> String {
            let raw = try bytes(Int(try integer(2)))
            guard let value = String(bytes: raw, encoding: .utf8) else {
                throw GuestSecretBundleError.invalid("encoding")
            }
            return value
        }
    }
}

/// Reads the inherited `secret-input` pipe within a deadline (worker side).
public enum GuestSecretInput {
    public static let descriptor: Int32 = 11

    /// Reads to EOF, decodes strictly, checks the binding and closes the
    /// descriptor. Errors carry fixed reasons only.
    public static func read(descriptor: Int32 = descriptor, expected: GuestSecretBinding,
                            deadline: Duration = .seconds(10)) throws -> GuestSecretMaterial {
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else {
            throw GuestSecretBundleError.invalid("descriptor type")
        }
        var buffer = [UInt8]()
        defer { GuestSecretBundleCodec.zero(&buffer) }
        buffer.reserveCapacity(64 * 1024)
        let clock = ContinuousClock()
        let end = clock.now + deadline
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        defer { GuestSecretBundleCodec.zero(&chunk) }
        while true {
            let remaining = end - clock.now
            guard remaining > .zero else { throw GuestSecretBundleError.invalid("deadline") }
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(remaining.components.seconds * 1000 + 1, 1_000))
            let ready = poll(&request, 1, milliseconds)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw GuestSecretBundleError.invalid("poll") }
            if ready == 0 { continue }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            guard count >= 0 else { throw GuestSecretBundleError.invalid("read") }
            if count == 0 { break }
            guard buffer.count + count <= GuestSecretBundleCodec.maximumBytes else {
                throw GuestSecretBundleError.invalid("bundle size")
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
        let (binding, material) = try GuestSecretBundleCodec.decode(buffer)
        guard binding == expected else {
            material.clear()
            throw GuestSecretBundleError.invalid("binding")
        }
        return material
    }
}
