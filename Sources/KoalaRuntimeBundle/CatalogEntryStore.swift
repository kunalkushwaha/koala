import Crypto
import KoalaSystem
import Foundation
import KoalaCore

public struct CatalogEntryStore: Sendable {
    public let root: URL
    public let trustStore: RuntimeTrustStore
    public let limits: CatalogEntryLimits

    public init(
        root: URL, trustStore: RuntimeTrustStore,
        limits: CatalogEntryLimits = .init()
    ) throws {
        self.root = root.standardizedFileURL
        self.trustStore = trustStore; self.limits = limits
        _ = try CatalogOwnedDirectory(url: self.root)
    }

    public func verify(digest: String) throws -> VerifiedCatalogEntry {
        guard Self.validDigest(digest) else { throw CatalogEntryError.notFound }
        let hierarchy = try openEntry(digest)
        let manifestFile = try Self.readFile(
            in: hierarchy.entry, name: "manifest.json",
            maximumBytes: limits.maximumManifestBytes)
        let signatureFile = try Self.readFile(
            in: hierarchy.entry, name: "signature.json",
            maximumBytes: limits.maximumSignatureBytes)
        let parsed = try CatalogManifestParser.parse(
            manifestFile.data, maximumBytes: limits.maximumManifestBytes)
        let observedDigest = "sha256:" + Self.sha256Hex(parsed.canonical)
        guard observedDigest == digest else { throw CatalogEntryError.corrupt }
        let envelope: RuntimeSignatureEnvelope
        do {
            envelope = try RuntimeManifestParser.parseEnvelope(
                signatureFile.data,
                limits: RuntimeBundleLimits(
                    maximumManifestBytes: limits.maximumManifestBytes,
                    maximumSignatureBytes: limits.maximumSignatureBytes))
        } catch RuntimeBundleError.resourceExhausted {
            throw CatalogEntryError.resourceExhausted
        } catch { throw CatalogEntryError.corrupt }
        guard envelope.payloadSHA256 == String(digest.dropFirst(7)) else {
            throw CatalogEntryError.corrupt
        }
        do {
            try trustStore.verify(
                keyID: envelope.keyID, signature: envelope.signature,
                payload: parsed.canonical)
        } catch { throw CatalogEntryError.untrusted }
        return VerifiedCatalogEntry(
            digest: digest, manifest: parsed.manifest,
            canonicalManifest: parsed.canonical, keyID: envelope.keyID,
            directory: hierarchy.entry.url,
            manifestIdentity: manifestFile.identity,
            signatureIdentity: signatureFile.identity)
    }

    private func openEntry(_ digest: String) throws -> (
        root: CatalogOwnedDirectory, catalogs: CatalogOwnedDirectory,
        sha256: CatalogOwnedDirectory, entry: CatalogOwnedDirectory
    ) {
        let rootDirectory = try CatalogOwnedDirectory(url: root)
        let catalogs = try CatalogOwnedDirectory(parent: rootDirectory, name: "catalogs")
        let sha256 = try CatalogOwnedDirectory(parent: catalogs, name: "sha256")
        let entry = try CatalogOwnedDirectory(
            parent: sha256, name: String(digest.dropFirst(7)))
        return (rootDirectory, catalogs, sha256, entry)
    }

    private static func readFile(
        in directory: CatalogOwnedDirectory, name: String, maximumBytes: Int
    ) throws -> (data: Data, identity: RuntimeFileIdentity) {
        let opened = try directory.openRegular(name)
        defer { close(opened.descriptor) }
        guard opened.status.st_size >= 0,
              opened.status.st_size <= maximumBytes else {
            throw CatalogEntryError.resourceExhausted
        }
        var data = Data(); data.reserveCapacity(Int(opened.status.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                LibC.read(opened.descriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw CatalogEntryError.corrupt
            }
            guard data.count <= maximumBytes - count else {
                throw CatalogEntryError.resourceExhausted
            }
            data.append(buffer, count: count)
        }
        guard data.count == opened.status.st_size else {
            throw CatalogEntryError.corrupt
        }
        return (data, RuntimeFileIdentity(
            device: UInt64(opened.status.st_dev), inode: UInt64(opened.status.st_ino),
            sizeBytes: Int64(opened.status.st_size),
            changeNanoseconds: replacementStamp(opened.status)))
    }

    private static func validDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:") && value.count == 71
            && value.dropFirst(7).utf8.allSatisfy {
                (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
            }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// Internal, not private, so S02A1's fuzz target can reach parse.
enum CatalogManifestParser {
    static func parse(
        _ data: Data, maximumBytes: Int
    ) throws -> (manifest: CatalogManifest, canonical: Data) {
        let document: StrictJSONDocument
        do {
            document = try StrictJSONDocument.parse(
                data, maximumBytes: maximumBytes, maximumDepth: 16)
        } catch let error as StrictJSONDocumentError {
            if case .tooLarge = error { throw CatalogEntryError.resourceExhausted }
            throw CatalogEntryError.corrupt
        } catch { throw CatalogEntryError.corrupt }
        guard data == document.canonicalData,
              case .object(let root) = document.root else {
            throw CatalogEntryError.corrupt
        }
        let required: Set<String> = [
            "schemaVersion", "catalogId", "catalogVersion", "platform", "profile",
            "imageDigest", "runtimeFamily", "resources", "provenance",
        ]
        let optional: Set<String> = ["signedPayloadDigest"]
        guard required.isSubset(of: Set(root.keys)),
              Set(root.keys).isSubset(of: required.union(optional)),
              integer(root["schemaVersion"]) == 1,
              let catalogID = string(root["catalogId"]), validName(catalogID),
              let catalogVersion = integer(root["catalogVersion"]), catalogVersion >= 1,
              string(root["platform"]) == HostPlatform.guest,
              let profileValue = string(root["profile"]),
              let profile = RuntimeProfileFamily(rawValue: profileValue),
              let imageDigest = string(root["imageDigest"]), validDigest(imageDigest),
              let runtimeFamily = string(root["runtimeFamily"]), validName(runtimeFamily),
              case .object(let resources)? = root["resources"],
              Set(resources.keys) == Set([
                "vcpus", "memoryMiB", "diskMiB", "measured", "status",
              ]),
              let vcpus = integer(resources["vcpus"]), (1...32).contains(vcpus),
              let memory = integer(resources["memoryMiB"]),
              (128...131_072).contains(memory),
              let disk = integer(resources["diskMiB"]),
              disk >= 256 && disk <= 1_048_576,
              boolean(resources["measured"]) == true,
              string(resources["status"]) == "selected-default",
              case .object(let provenance)? = root["provenance"],
              Set(provenance.keys) == Set(["sourceReference", "packageLockSHA256"]),
              let source = string(provenance["sourceReference"]),
              (1...256).contains(source.count),
              let packageLock = string(provenance["packageLockSHA256"]),
              validHex(packageLock, count: 64) else {
            throw CatalogEntryError.corrupt
        }
        let signedPayload = root["signedPayloadDigest"].flatMap(string)
        guard signedPayload == nil || validDigest(signedPayload!) else {
            throw CatalogEntryError.corrupt
        }
        return (CatalogManifest(
            catalogId: catalogID, catalogVersion: catalogVersion,
            profile: profile, imageDigest: imageDigest,
            runtimeFamily: runtimeFamily,
            resources: CatalogResources(
                vcpus: vcpus, memoryMiB: memory, diskMiB: disk),
            provenance: CatalogProvenance(
                sourceReference: source, packageLockSHA256: packageLock),
            signedPayloadDigest: signedPayload), document.canonicalData)
    }

    private static func string(_ node: JSONNode?) -> String? {
        guard let node, case .string(let value) = node else { return nil }
        return value
    }

    private static func integer(_ node: JSONNode?) -> Int64? {
        guard let node, case .integer(let value) = node else { return nil }
        return value
    }

    private static func boolean(_ node: JSONNode?) -> Bool? {
        guard let node, case .bool(let value) = node else { return nil }
        return value
    }

    private static func validName(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count),
              let first = value.utf8.first, alphaNumeric(first) else { return false }
        return value.utf8.dropFirst().allSatisfy {
            alphaNumeric($0) || [0x2e, 0x5f, 0x3a, 0x2d].contains($0)
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:") && validHex(String(value.dropFirst(7)), count: 64)
    }

    private static func validHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }

    private static func alphaNumeric(_ value: UInt8) -> Bool {
        (0x30...0x39).contains(value) || (0x41...0x5a).contains(value)
            || (0x61...0x7a).contains(value)
    }
}

private final class CatalogOwnedDirectory {
    let descriptor: Int32
    let url: URL

    init(url: URL) throws {
        self.url = url
        descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw CatalogEntryError.notFound }
            throw CatalogEntryError.corrupt
        }
        // deinit closes the descriptor when validation throws (see deinit).
        try Self.validate(descriptor)
    }

    init(parent: CatalogOwnedDirectory, name: String) throws {
        guard Self.validComponent(name) else { throw CatalogEntryError.corrupt }
        self.url = parent.url.appendingPathComponent(name, isDirectory: true)
        descriptor = name.withCString {
            openat(parent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { throw CatalogEntryError.notFound }
            throw CatalogEntryError.corrupt
        }
        // deinit closes the descriptor when validation throws (see deinit).
        try Self.validate(descriptor)
    }

    // The only close: it also runs when an init throws after the open, so the
    // inits never close (a second close could hit a reused number).
    deinit { if descriptor >= 0 { close(descriptor) } }

    func openRegular(_ name: String) throws -> (descriptor: Int32, status: stat) {
        guard Self.validComponent(name) else { throw CatalogEntryError.corrupt }
        let value = name.withCString {
            openat(descriptor, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard value >= 0 else {
            if errno == ENOENT { throw CatalogEntryError.notFound }
            throw CatalogEntryError.corrupt
        }
        var status = stat()
        guard fstat(value, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
            close(value); throw CatalogEntryError.corrupt
        }
        return (value, status)
    }

    private static func validate(_ descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
            throw CatalogEntryError.corrupt
        }
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\0")
    }
}
