import Crypto
import KoalaSystem
import Foundation

public struct RuntimeBundleStore: Sendable {
    public let root: URL
    public let trustStore: RuntimeTrustStore
    public let limits: RuntimeBundleLimits
    /// C26 (#309): remember each artifact's verification in `ROOT/verified`
    /// (the manager's own store and an import into it). Off for a release
    /// folder, whose files must match its signed index exactly.
    public let remembersVerification: Bool
    /// C26: a file changed less than this before its hash began is not
    /// remembered (hashed again next time): the change time ticks coarsely,
    /// so a change in the same tick as the last one could keep the stamp (as
    /// Git's "racily clean" files). Tests set it to zero.
    let recordMinimumAge: TimeInterval

    private let bundlesRoot: URL

    public init(
        root: URL,
        trustStore: RuntimeTrustStore,
        limits: RuntimeBundleLimits = .init(),
        remembersVerification: Bool = false
    ) throws {
        try self.init(
            root: root, trustStore: trustStore, limits: limits,
            remembersVerification: remembersVerification, recordMinimumAge: 2)
    }

    init(
        root: URL,
        trustStore: RuntimeTrustStore,
        limits: RuntimeBundleLimits,
        remembersVerification: Bool,
        recordMinimumAge: TimeInterval
    ) throws {
        self.recordMinimumAge = recordMinimumAge
        self.root = root.standardizedFileURL
        self.trustStore = trustStore
        self.limits = limits
        self.remembersVerification = remembersVerification
        self.bundlesRoot = self.root
            .appendingPathComponent("bundles", isDirectory: true)
            .appendingPathComponent("sha256", isDirectory: true)
        _ = try OwnedDirectory(url: self.root)
    }

    public func verify(digest: String) throws -> VerifiedRuntimeBundle {
        guard Self.validDigest(digest) else { throw RuntimeBundleError.notFound }
        let hierarchy = try openBundle(digest)
        let manifestFile = try Self.readFile(
            in: hierarchy.bundle,
            name: "manifest.json",
            maximumBytes: limits.maximumManifestBytes)
        let signatureFile = try Self.readFile(
            in: hierarchy.bundle,
            name: "signature.json",
            maximumBytes: limits.maximumSignatureBytes)
        let parsed = try RuntimeManifestParser.parseManifest(
            manifestFile.data,
            limits: limits)
        guard parsed.manifest.runtimeDigest == digest else {
            throw RuntimeBundleError.corrupt
        }
        let envelope = try RuntimeManifestParser.parseEnvelope(
            signatureFile.data,
            limits: limits)
        guard envelope.payloadSHA256 == Self.sha256Hex(parsed.canonical) else {
            throw RuntimeBundleError.corrupt
        }
        try trustStore.verify(
            keyID: envelope.keyID,
            signature: envelope.signature,
            payload: parsed.canonical)

        var artifacts: [VerifiedRuntimeArtifact] = []
        for descriptor in parsed.manifest.artifacts {
            let observed = try checkArtifact(
                hierarchy, bundle: String(digest.dropFirst(7)), descriptor: descriptor)
            artifacts.append(VerifiedRuntimeArtifact(
                descriptor: descriptor,
                url: hierarchy.blobSHA.url.appendingPathComponent(descriptor.sha256),
                identity: observed.identity,
                verification: observed.verification))
        }

        return VerifiedRuntimeBundle(
            manifest: parsed.manifest,
            canonicalManifest: parsed.canonical,
            keyID: envelope.keyID,
            directory: hierarchy.bundle.url,
            manifestIdentity: manifestFile.identity,
            signatureIdentity: signatureFile.identity,
            artifacts: artifacts)
    }

    public func revalidate(
        artifact: VerifiedRuntimeArtifact,
        in bundle: VerifiedRuntimeBundle
    ) throws {
        guard bundle.directory == bundleDirectory(bundle.manifest.runtimeDigest),
              bundle.artifacts.contains(artifact) else {
            throw RuntimeBundleError.corrupt
        }
        let hierarchy = try openBundle(bundle.manifest.runtimeDigest)
        let expected = hierarchy.blobSHA.url.appendingPathComponent(
            artifact.descriptor.sha256)
        guard expected.standardizedFileURL == artifact.url.standardizedFileURL else {
            throw RuntimeBundleError.corrupt
        }
        let observed = try checkArtifact(
            hierarchy, bundle: String(bundle.manifest.runtimeDigest.dropFirst(7)),
            descriptor: artifact.descriptor)
        guard observed.identity == artifact.identity else {
            throw RuntimeBundleError.corrupt
        }
    }

    /// C26 (#309): an artifact file's content, hashed, or remembered from an
    /// earlier hash of this same file. The file is opened and checked as
    /// before (no-follow, regular, the user's, owner-only, the expected
    /// size); a record of an earlier match counts only when it names the
    /// descriptor's SHA-256 and its stamp equals the open file's. A hash
    /// that matches writes the record, if the file's stamp held throughout.
    private func checkArtifact(
        _ hierarchy: (store: (root: OwnedDirectory, bundles: OwnedDirectory, sha256: OwnedDirectory),
                      bundle: OwnedDirectory, blobs: OwnedDirectory, blobSHA: OwnedDirectory),
        bundle: String,
        descriptor: RuntimeArtifactDescriptor
    ) throws -> (identity: RuntimeFileIdentity, verification: RuntimeArtifactVerification) {
        let opened = try Self.openRegular(in: hierarchy.blobSHA, name: descriptor.sha256)
        defer { close(opened.descriptor) }
        guard descriptor.sizeBytes >= 0,
              descriptor.sizeBytes <= limits.maximumArtifactBytes,
              opened.status.st_size == descriptor.sizeBytes else {
            throw RuntimeBundleError.corrupt
        }
        let stamp = VerificationStamp(opened.status)
        let recordName = bundle + "." + descriptor.sha256
        if remembersVerification,
           let record = Self.readRecord(hierarchy.store.root, name: recordName),
           record.sha256 == descriptor.sha256, record.stamp == stamp {
            return (Self.identity(opened.status), .remembered)
        }
        let began = Date().timeIntervalSince1970
        let observed = try Self.hash(
            descriptor: opened.descriptor, expectedBytes: descriptor.sizeBytes)
        guard observed == descriptor.sha256 else { throw RuntimeBundleError.corrupt }
        var after = stat()
        if remembersVerification, fstat(opened.descriptor, &after) == 0, VerificationStamp(after) == stamp,
           Double(stamp.changeNanoseconds) / 1e9 <= began - recordMinimumAge {
            Self.writeRecord(
                hierarchy.store.root, name: recordName,
                record: VerificationRecord(sha256: observed, stamp: stamp))
        }
        return (Self.identity(opened.status), .hashed)
    }

    public func availability(
        current: VerifiedRuntimeBundle,
        capabilities: RuntimeHostCapabilities
    ) throws -> [RuntimeAvailabilityEntry] {
        let store = try openStore()
        let names = try Self.directoryNames(store.sha256)
        guard names.count <= limits.maximumBundleEntries else {
            throw RuntimeBundleError.resourceExhausted
        }

        var result: [RuntimeAvailabilityEntry] = []
        for name in names.sorted() where Self.validHex(name) {
            let digest = "sha256:" + name
            if digest == current.manifest.runtimeDigest { continue }
            do {
                let candidate = try verify(digest: digest)
                try RuntimeCompatibilityPolicy.validate(
                    current: current,
                    candidate: candidate,
                    capabilities: capabilities)
                result.append(RuntimeAvailabilityEntry(
                    digest: digest,
                    status: .compatible))
            } catch let error as RuntimeBundleError {
                result.append(RuntimeAvailabilityEntry(
                    digest: digest,
                    status: .rejected,
                    rejectionCode: error.code))
            } catch {
                result.append(RuntimeAvailabilityEntry(
                    digest: digest,
                    status: .rejected,
                    rejectionCode: RuntimeBundleError.corrupt.code))
            }
        }
        return result
    }

    private func openStore() throws -> (
        root: OwnedDirectory,
        bundles: OwnedDirectory,
        sha256: OwnedDirectory
    ) {
        let rootDirectory = try OwnedDirectory(url: root)
        let bundles = try OwnedDirectory(parent: rootDirectory, name: "bundles")
        let sha256 = try OwnedDirectory(parent: bundles, name: "sha256")
        return (rootDirectory, bundles, sha256)
    }

    private func openBundle(_ digest: String) throws -> (
        store: (
            root: OwnedDirectory,
            bundles: OwnedDirectory,
            sha256: OwnedDirectory
        ),
        bundle: OwnedDirectory,
        blobs: OwnedDirectory,
        blobSHA: OwnedDirectory
    ) {
        let store = try openStore()
        let bundle = try OwnedDirectory(
            parent: store.sha256,
            name: String(digest.dropFirst(7)))
        let blobs = try OwnedDirectory(parent: bundle, name: "blobs")
        let blobSHA = try OwnedDirectory(parent: blobs, name: "sha256")
        return (store, bundle, blobs, blobSHA)
    }

    private func bundleDirectory(_ digest: String) -> URL {
        bundlesRoot.appendingPathComponent(String(digest.dropFirst(7)), isDirectory: true)
    }

    private static func directoryNames(_ directory: OwnedDirectory) throws -> [String] {
        let duplicate = fcntl(directory.descriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw RuntimeBundleError.corrupt }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            throw RuntimeBundleError.corrupt
        }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw RuntimeBundleError.corrupt }
        return names
    }

    private static func openRegular(
        in directory: OwnedDirectory,
        name: String
    ) throws -> (descriptor: Int32, status: stat) {
        guard validComponent(name) else { throw RuntimeBundleError.corrupt }
        let descriptor = name.withCString {
            openat(directory.descriptor, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { throw RuntimeBundleError.notFound }
            throw RuntimeBundleError.corrupt
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(),
              (status.st_mode & 0o077) == 0,
              status.st_size >= 0 else {
            close(descriptor)
            throw RuntimeBundleError.corrupt
        }
        return (descriptor, status)
    }

    private static func readFile(
        in directory: OwnedDirectory,
        name: String,
        maximumBytes: Int
    ) throws -> (data: Data, identity: RuntimeFileIdentity) {
        let opened = try openRegular(in: directory, name: name)
        defer { close(opened.descriptor) }
        guard opened.status.st_size <= maximumBytes else {
            throw RuntimeBundleError.resourceExhausted
        }
        var data = Data()
        data.reserveCapacity(Int(opened.status.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                LibC.read(opened.descriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw RuntimeBundleError.corrupt
            }
            guard data.count <= maximumBytes - count else {
                throw RuntimeBundleError.resourceExhausted
            }
            data.append(buffer, count: count)
        }
        guard data.count == opened.status.st_size else {
            throw RuntimeBundleError.corrupt
        }
        return (data, identity(opened.status))
    }

    private static func hash(descriptor: Int32, expectedBytes: Int64) throws -> String {
        var hasher = SHA256()
        var observed: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                LibC.read(descriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw RuntimeBundleError.corrupt
            }
            let (next, overflow) = observed.addingReportingOverflow(Int64(count))
            guard !overflow, next <= expectedBytes else {
                throw RuntimeBundleError.corrupt
            }
            observed = next
            hasher.update(data: Data(buffer[0..<count]))
        }
        guard observed == expectedBytes else { throw RuntimeBundleError.corrupt }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// C26: the directory of remembered verifications, `ROOT/verified`.
    static let recordsDirectory = "verified"
    private static let maximumRecordBytes = 4_096

    /// A remembered verification, or nil when there is none or it fails any
    /// check (then the file is hashed again; a record is never trusted
    /// otherwise).
    private static func readRecord(_ root: OwnedDirectory, name: String) -> VerificationRecord? {
        guard let directory = try? OwnedDirectory(parent: root, name: recordsDirectory),
              let file = try? readFile(in: directory, name: name, maximumBytes: maximumRecordBytes),
              let record = try? JSONDecoder().decode(VerificationRecord.self, from: file.data),
              record.schemaVersion == VerificationRecord.currentSchema else { return nil }
        return record
    }

    /// Writes a record under a temporary name and renames it into place.
    /// A failure leaves no record: the next verify hashes again.
    private static func writeRecord(_ root: OwnedDirectory, name: String, record: VerificationRecord) {
        guard validComponent(name),
              let data = try? JSONEncoder().encode(record) else { return }
        _ = recordsDirectory.withCString { mkdirat(root.descriptor, $0, 0o700) }
        guard let directory = try? OwnedDirectory(parent: root, name: recordsDirectory) else { return }
        let temporary = ".\(name).\(UUID().uuidString.lowercased())"
        let descriptor = temporary.withCString {
            openat(directory.descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { return }
        let written = data.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == data.count,
              temporary.withCString({ from in
                  name.withCString { renameat(directory.descriptor, from, directory.descriptor, $0) }
              }) == 0 else {
            _ = temporary.withCString { unlinkat(directory.descriptor, $0, 0) }
            return
        }
    }

    private static func identity(_ status: stat) -> RuntimeFileIdentity {
        RuntimeFileIdentity(
            device: UInt64(status.st_dev),
            inode: UInt64(status.st_ino),
            sizeBytes: Int64(status.st_size),
            changeNanoseconds: replacementStamp(status))
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\0")
    }

    private static func validDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:")
            && value.count == 71
            && validHex(String(value.dropFirst(7)))
    }

    private static func validHex(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }
}

private final class OwnedDirectory {
    let descriptor: Int32
    let url: URL

    init(url: URL) throws {
        self.url = url
        descriptor = open(
            url.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw RuntimeBundleError.notFound }
            throw RuntimeBundleError.corrupt
        }
        // deinit closes the descriptor when validation throws (see deinit).
        try Self.validate(descriptor)
    }

    init(parent: OwnedDirectory, name: String) throws {
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\0") else {
            throw RuntimeBundleError.corrupt
        }
        self.url = parent.url.appendingPathComponent(name, isDirectory: true)
        descriptor = name.withCString {
            openat(
                parent.descriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { throw RuntimeBundleError.notFound }
            throw RuntimeBundleError.corrupt
        }
        // deinit closes the descriptor when validation throws (see deinit).
        try Self.validate(descriptor)
    }

    // The only close: it also runs when an init throws after the open, so the
    // inits never close (a second close could hit a reused number).
    deinit { if descriptor >= 0 { close(descriptor) } }

    private static func validate(_ descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(),
              (status.st_mode & 0o777) == 0o700 else {
            throw RuntimeBundleError.corrupt
        }
    }
}

/// C26 (#309): what a remembered verification is tied to: the file's device,
/// inode, size, and change and modification times in nanoseconds, on both
/// platforms (`RuntimeFileIdentity` leaves the change time out on Darwin,
/// L01A, so it isn't reused here). The kernel moves the change time on every
/// write, truncate, chmod, chown, rename or link.
struct VerificationStamp: Codable, Equatable {
    let device: UInt64
    let inode: UInt64
    let sizeBytes: Int64
    let changeNanoseconds: Int64
    let modificationNanoseconds: Int64

    init(_ status: stat) {
        device = UInt64(status.st_dev)
        inode = UInt64(status.st_ino)
        sizeBytes = Int64(status.st_size)
        #if canImport(Darwin)
        changeNanoseconds = Int64(status.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(status.st_ctimespec.tv_nsec)
        modificationNanoseconds = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(status.st_mtimespec.tv_nsec)
        #else
        changeNanoseconds = Int64(status.st_ctim.tv_sec) * 1_000_000_000 + Int64(status.st_ctim.tv_nsec)
        modificationNanoseconds = Int64(status.st_mtim.tv_sec) * 1_000_000_000 + Int64(status.st_mtim.tv_nsec)
        #endif
    }
}

/// C26: `ROOT/verified/BUNDLE.BLOB`, written after a hash matched.
struct VerificationRecord: Codable, Equatable {
    static let currentSchema = 1
    let schemaVersion: Int
    let sha256: String
    let stamp: VerificationStamp

    init(sha256: String, stamp: VerificationStamp) {
        schemaVersion = Self.currentSchema
        self.sha256 = sha256
        self.stamp = stamp
    }
}
