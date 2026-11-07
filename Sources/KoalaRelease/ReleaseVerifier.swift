import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import KoalaCore
import KoalaRuntimeBundle

/// The result of a successful verification.
public struct VerifiedRelease {
    public let index: ReleaseIndex
    public let leanDigest: String
    /// Absent in a lean-only release (the preview).
    public let fullDigest: String?
    public let catalogDigest: String?
    public let fullRoot: (digest: String, sizeBytes: Int64)?
    public let bundleBytes: [String: Int64]
}

/// Trusted release keys: `{"keyId": "base64 Ed25519 public key"}`.
public enum ReleaseTrust {
    /// S02A2B1: a trust file holds a few keys.
    public static let maximumBytes: Int64 = 1 << 20

    public static func load(_ url: URL) throws -> [String: Data] {
        let object = try ReleaseJSON.object(ReleaseFiles.read(url, maximumBytes: maximumBytes))
        var keys: [String: Data] = [:]
        for (keyID, value) in object {
            guard let text = value as? String, let raw = Data(base64Encoded: text), raw.count == 32 else {
                throw ReleaseError.invalid("trust file: \(keyID) is not a base64 32-byte key")
            }
            keys[keyID] = raw
        }
        guard !keys.isEmpty else { throw ReleaseError.invalid("trust file has no keys") }
        return keys
    }
}

/// Verifies a release folder with the same stores the manager uses, plus
/// the release-level checks: signed index, exact file set, content-derived
/// runtime digests and catalog-to-runtime consistency.
public enum ReleaseVerifier {
    /// What differs in a bundle made for another host (L05B).
    static let otherHost: [RuntimeCompatibilityFailure: String] = [
        .platform: "platform", .deviceProfile: "device profile", .sandbox: "worker confinement",
    ]

    public static func verify(_ release: URL, trust: [String: Data]) throws -> VerifiedRelease {
        let root = release.standardizedFileURL
        let indexData = try ReleaseFiles.read(root.appendingPathComponent(ReleaseIndex.fileName),
                                              maximumBytes: ReleaseOCI.maximumIndexBytes)
        let signature = try ReleaseFiles.read(root.appendingPathComponent(ReleaseIndex.signatureName),
                                              maximumBytes: ReleaseOCI.maximumSignatureBytes)
        let signer = try ReleaseSignature.verify(signature, payload: indexData, trust: trust)
        let index: ReleaseIndex
        do { index = try JSONDecoder().decode(ReleaseIndex.self, from: indexData) }
        catch { throw ReleaseError.verification("release index shape") }
        guard try ReleaseJSON.encode(index) == indexData, index.schemaVersion == 1, index.keyId == signer else {
            throw ReleaseError.verification("release index is not canonical or names another key")
        }
        guard try ReleaseFiles.listing(root) == index.files else {
            throw ReleaseError.verification("the files differ from the signed index (added, removed or changed)")
        }

        let trustStore = try RuntimeTrustStore(keys: trust)
        let bundles = try RuntimeBundleStore(root: root, trustStore: trustStore)
        let catalogs = try CatalogEntryStore(root: root, trustStore: trustStore)
        let full = index.runtimes["full"]
        guard let lean = index.runtimes["lean"], Set(index.runtimes.keys).isSubset(of: ["lean", "full"]),
              full == nil ? index.catalogs.isEmpty
                  : (index.catalogs.count == 1 && index.catalogs[ReleaseConstants.catalogID] != nil) else {
            throw ReleaseError.verification("the index must name the lean runtime, and the catalog exactly when it names the full runtime")
        }
        var bundleBytes: [String: Int64] = [:]
        var verified: [String: VerifiedRuntimeBundle] = [:]
        let runtimes = [("lean", lean, RuntimeProfileFamily.lean)] + (full.map { [("full", $0, RuntimeProfileFamily.full)] } ?? [])
        for (name, runtime, family) in runtimes {
            let bundle: VerifiedRuntimeBundle
            do { bundle = try bundles.verify(digest: runtime.digest) }
            catch RuntimeBundleError.incompatible(let reason) where Self.otherHost[reason] != nil {
                // L05B: a sound bundle made for another host.
                throw ReleaseError.verification(
                    "the \(name) bundle is for another host: its \(Self.otherHost[reason]!) (\(reason.rawValue))")
            } catch let error as RuntimeBundleError { throw ReleaseError.verification("\(name) bundle: \(error.code)") }
            guard bundle.manifest.profileFamily == family, bundle.manifest.filesystemBuilder == runtime.family,
                  try ReleaseBuilder.runtimeDigest(of: bundle.manifest) == runtime.digest else {
                throw ReleaseError.verification("\(name) runtime digest is not its content digest, or its family differs")
            }
            bundleBytes[runtime.digest] = bundle.manifest.artifacts.reduce(0) { $0 + $1.sizeBytes }
            verified[name] = bundle
        }
        guard let full, let catalogDigest = index.catalogs[ReleaseConstants.catalogID] else {
            return VerifiedRelease(index: index, leanDigest: lean.digest, fullDigest: nil, catalogDigest: nil,
                                   fullRoot: nil, bundleBytes: bundleBytes)
        }
        let entry: VerifiedCatalogEntry
        do { entry = try catalogs.verify(digest: catalogDigest) }
        catch let error as CatalogEntryError { throw ReleaseError.verification("catalog: \(error.code)") }
        let roles = Dictionary(uniqueKeysWithValues: verified["full"]!.manifest.artifacts.map { ($0.role, $0) })
        guard let rootArtifact = roles["root-filesystem"], let lock = roles["package-lock"],
              entry.manifest.catalogId == ReleaseConstants.catalogID, entry.manifest.profile == .full,
              entry.manifest.runtimeFamily == full.family,
              entry.manifest.imageDigest == "sha256:\(rootArtifact.sha256)",
              entry.manifest.provenance.packageLockSHA256 == lock.sha256,
              entry.manifest.resources.diskMiB * 1_048_576 <= rootArtifact.sizeBytes else {
            throw ReleaseError.verification("the catalog entry does not match the full runtime")
        }
        return VerifiedRelease(
            index: index, leanDigest: lean.digest, fullDigest: full.digest, catalogDigest: catalogDigest,
            fullRoot: ("sha256:\(rootArtifact.sha256)", rootArtifact.sizeBytes), bundleBytes: bundleBytes)
    }
}

/// Imports a verified release into a manager's artifact root and state
/// (the manager must not be running: the state store takes its lock).
public enum ReleaseImporter {
    public struct Result {
        public let configuration: [String: Any]
        public let imported: [String]
        public let alreadyPresent: [String]
        /// C36 (#398): units that were present but failed their check, and
        /// were replaced from this release.
        public var replaced: [String] = []
    }

    /// C36 (#398): whether the runtime that `manager.json`'s keys name
    /// (`ReleaseImporter.Result.configuration`) is whole in the artifact
    /// root: nil when every bundle and catalog entry matches its digest and
    /// signature, else what failed. A file checked before and unchanged since
    /// (C26's record) isn't hashed again.
    public static func damage(in runtime: [String: Any], artifactRoot: URL) -> String? {
        let keys = (runtime["runtimeTrustKeys"] as? [String: String] ?? [:]).compactMapValues { Data(base64Encoded: $0) }
        let digests = { (key: String) in ((runtime[key] as? [String: String]) ?? [:]).values.sorted() }
        let bundles = Set(digests("defaultRuntimeDigests") + digests("runtimeDigestsByFamily")).sorted()
        do {
            let trustStore = try RuntimeTrustStore(keys: keys)
            let store = try RuntimeBundleStore(root: artifactRoot, trustStore: trustStore, remembersVerification: true)
            for digest in bundles {
                do { _ = try store.verify(digest: digest) } catch { return "runtime \(digest): \(error)" }
            }
            let entries = digests("catalogDigests")
            guard !entries.isEmpty else { return nil }
            let catalogs = try CatalogEntryStore(root: artifactRoot, trustStore: trustStore)
            for digest in entries {
                do { _ = try catalogs.verify(digest: digest) } catch { return "catalog \(digest): \(error)" }
            }
        } catch {
            return "the runtime store: \(error)"
        }
        return nil
    }

    public static func importRelease(
        _ release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL, now: Date = Date()
    ) async throws -> Result {
        let verified = try ReleaseVerifier.verify(release, trust: trust)
        let source = release.standardizedFileURL
        let target = artifactRoot.standardizedFileURL
        for path in ["", "bundles", "bundles/sha256", "catalogs", "catalogs/sha256"] {
            try ReleaseFiles.directory(target.appendingPathComponent(path))
        }
        var imported: [String] = [], present: [String] = [], replaced: [String] = []
        let bundles = [verified.leanDigest] + (verified.fullDigest.map { [$0] } ?? [])
        let units = bundles.map { (digest: $0, unit: "bundles/sha256/\($0.dropFirst(7))") }
            + (verified.catalogDigest.map { [(digest: $0, unit: "catalogs/sha256/\($0.dropFirst(7))")] } ?? [])
        let trustStore = try RuntimeTrustStore(keys: trust)
        // C26 (#309): the manager's store: this verify is remembered, so the
        // runtime's first start doesn't hash it again.
        let store = try RuntimeBundleStore(root: target, trustStore: trustStore, remembersVerification: true)
        let catalogs = try CatalogEntryStore(root: target, trustStore: trustStore)
        let check = { (digest: String, unit: String) throws in
            if unit.hasPrefix("catalogs/") { _ = try catalogs.verify(digest: digest) } else { _ = try store.verify(digest: digest) }
        }
        for (digest, unit) in units {
            let destination = target.appendingPathComponent(unit)
            let exists = FileManager.default.fileExists(atPath: destination.path)
            // C36 (#398): a unit already present is kept only when it passes
            // its check; a damaged one is replaced from this verified release.
            if exists, (try? check(digest, unit)) != nil { present.append(unit); continue }
            // Copy into a sibling staging name, then rename, so a crash never
            // leaves a partial bundle under its digest.
            let suffix = UUID().uuidString.lowercased()
            let staging = target.appendingPathComponent(unit + ".importing-\(suffix)")
            try copyTree(from: source.appendingPathComponent(unit), to: staging)
            if exists {
                // The damaged unit moves aside first; a crash after this
                // leaves the digest's name free, so the next import adds it.
                let aside = target.appendingPathComponent(unit + ".damaged-\(suffix)")
                guard rename(destination.path, aside.path) == 0 else {
                    let code = errno
                    try? FileManager.default.removeItem(at: staging)
                    throw ReleaseError.invalid("move aside \(unit): errno \(code)")
                }
                defer { try? FileManager.default.removeItem(at: aside) }
                guard rename(staging.path, destination.path) == 0 else {
                    throw ReleaseError.invalid("publish \(unit): errno \(errno)")
                }
                replaced.append(unit)
                continue
            }
            guard rename(staging.path, destination.path) == 0 else {
                throw ReleaseError.invalid("publish \(unit): errno \(errno)")
            }
            imported.append(unit)
        }
        // Verify what landed, with the manager's stores, before recording it.
        for (digest, unit) in units { try check(digest, unit) }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = formatter.string(from: now)
        let state = try StateStore(root: stateRoot, managerID: "koala-runtime-import")
        for digest in bundles {
            try await state.recordArtifact(ArtifactRecord(
                digest: digest, kind: "runtime-bundle", relativePath: "bundles/sha256/\(digest.dropFirst(7))",
                logicalBytes: verified.bundleBytes[digest] ?? 0, verifiedAt: stamp))
        }
        if let full = verified.fullDigest, let root = verified.fullRoot {
            try await state.recordArtifact(ArtifactRecord(
                digest: root.digest, kind: "catalog-root-ext4",
                relativePath: "bundles/sha256/\(full.dropFirst(7))/blobs/sha256/\(root.digest.dropFirst(7))",
                logicalBytes: root.sizeBytes, verifiedAt: stamp))
        }
        let configuration: [String: Any] = [
            "runtimeTrustKeys": trust.mapValues { $0.base64EncodedString() },
            "defaultRuntimeDigests": ["lean": verified.leanDigest],
            "catalogDigests": verified.catalogDigest.map { [ReleaseConstants.catalogID: $0] } ?? [String: String](),
            "runtimeDigestsByFamily": verified.fullDigest.map { [ReleaseConstants.fullFamily: $0] } ?? [String: String](),
        ]
        return Result(configuration: configuration, imported: imported, alreadyPresent: present, replaced: replaced)
    }

    private static func copyTree(from source: URL, to destination: URL) throws {
        try ReleaseFiles.directory(destination)
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path).sorted() {
            let from = source.appendingPathComponent(name), to = destination.appendingPathComponent(name)
            var status = stat()
            guard lstat(from.path, &status) == 0 else { throw ReleaseError.invalid("lstat \(from.path)") }
            switch status.st_mode & S_IFMT {
            case S_IFDIR: try copyTree(from: from, to: to)
            case S_IFREG: try ReleaseFiles.clone(from, to: to)
            default: throw ReleaseError.invalid("unexpected file type: \(from.path)")
            }
        }
    }
}
