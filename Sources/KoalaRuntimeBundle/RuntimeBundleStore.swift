import Crypto
import KoalaSystem
import Foundation

public struct RuntimeBundleStore: Sendable {
    public let root: URL
    public let trustStore: RuntimeTrustStore
    public let limits: RuntimeBundleLimits

    private let bundlesRoot: URL

    public init(
        root: URL,
        trustStore: RuntimeTrustStore,
        limits: RuntimeBundleLimits = .init()
    ) throws {
        self.root = root.standardizedFileURL
        self.trustStore = trustStore
        self.limits = limits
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
            let observed = try Self.hashFile(
                in: hierarchy.blobSHA,
                name: descriptor.sha256,
                expectedBytes: descriptor.sizeBytes,
                maximumBytes: limits.maximumArtifactBytes)
            guard observed.sha256 == descriptor.sha256 else {
                throw RuntimeBundleError.corrupt
            }
            artifacts.append(VerifiedRuntimeArtifact(
                descriptor: descriptor,
                url: hierarchy.blobSHA.url.appendingPathComponent(descriptor.sha256),
                identity: observed.identity))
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
        let observed = try Self.hashFile(
            in: hierarchy.blobSHA,
            name: artifact.descriptor.sha256,
            expectedBytes: artifact.descriptor.sizeBytes,
            maximumBytes: limits.maximumArtifactBytes)
        guard observed.identity == artifact.identity,
              observed.sha256 == artifact.descriptor.sha256 else {
            throw RuntimeBundleError.corrupt
        }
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

    private static func hashFile(
        in directory: OwnedDirectory,
        name: String,
        expectedBytes: Int64,
        maximumBytes: Int64
    ) throws -> (sha256: String, identity: RuntimeFileIdentity) {
        let opened = try openRegular(in: directory, name: name)
        defer { close(opened.descriptor) }
        guard expectedBytes >= 0,
              expectedBytes <= maximumBytes,
              opened.status.st_size == expectedBytes else {
            throw RuntimeBundleError.corrupt
        }
        var hasher = SHA256()
        var observed: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                LibC.read(opened.descriptor, $0.baseAddress, $0.count)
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
        return (
            hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            identity(opened.status))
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
