import ContainerizationEXT4
import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import KoalaRuntimeBundle
import KoalaSystem
import SystemPackage

public enum ReleaseError: Error, Equatable, CustomStringConvertible {
    case invalid(String)
    case verification(String)

    public var description: String {
        switch self {
        case .invalid(let message): "release: \(message)"
        case .verification(let message): "release verification failed: \(message)"
        }
    }
}

/// Fixed names and values of the v0.1 runtime release (R01B).
public enum ReleaseConstants {
    public static let catalogID = "ubuntu-24.04"
    public static let fullFamily = "ubuntu-24.04-full-v1"
    public static let leanBuilder = "koala-lean-v1"
    public static let adapterCommit = GuestAdapter.commit
    /// The provenance input naming the guest agent the adapter fields record.
    #if canImport(Darwin)
    static let vminitInput = "vminit-image"
    #else
    static let vminitInput = "vminitd-build"
    #endif
    /// W09B3's measured catalog defaults.
    public static let catalogResources = CatalogResources(vcpus: 2, memoryMiB: 1024, diskMiB: 8192)
    public static let zeroDigest = "sha256:" + String(repeating: "0", count: 64)
}

public struct ReleaseInputs {
    public let runtimeBuild: URL
    public let version: String
    public let keyID: String
    public let output: URL
    public let leanTranscript: URL
    public let fullTranscript: URL
    public let catalogResources: CatalogResources
    /// `lean` always; `full` adds the full runtime and the catalog entry.
    public let includeFull: Bool
    /// R02T: an existing lean control filesystem, used as is. A fresh one
    /// gets a random UUID and the build time, and so a new lean digest; a
    /// published one keeps the published digest.
    public let leanControl: URL?

    public init(runtimeBuild: URL, version: String, keyID: String, output: URL,
                leanTranscript: URL, fullTranscript: URL,
                catalogResources: CatalogResources = ReleaseConstants.catalogResources,
                includeFull: Bool = true, leanControl: URL? = nil) {
        self.includeFull = includeFull; self.leanControl = leanControl
        self.runtimeBuild = runtimeBuild; self.version = version; self.keyID = keyID
        self.output = output; self.leanTranscript = leanTranscript; self.fullTranscript = fullTranscript
        self.catalogResources = catalogResources
    }
}

/// Builds a signed release folder (an artifact-root layout plus an index)
/// from an R01A runtime build.
public enum ReleaseBuilder {
    public static func build(_ inputs: ReleaseInputs, key: Curve25519.Signing.PrivateKey) throws -> ReleaseIndex {
        guard ReleaseKeyID.isValid(inputs.keyID) else { throw ReleaseError.invalid("key ID") }
        guard (1...64).contains(inputs.version.utf8.count),
              inputs.version.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 47 }) else {
            throw ReleaseError.invalid("version must be 1-64 printable characters without '/'")
        }
        let build = inputs.runtimeBuild.standardizedFileURL
        let validator = (try? String(contentsOf: build.appendingPathComponent("validator.txt"), encoding: .utf8)) ?? ""
        guard validator.contains("R01A validation passed") else {
            throw ReleaseError.invalid("\(build.path) has no passing R01A validation (validator.txt)")
        }
        let provenanceURL = build.appendingPathComponent("provenance.json")
        let provenance = try ReleaseJSON.object(Data(contentsOf: provenanceURL))
        let inputsByName = Dictionary(uniqueKeysWithValues: try (provenance["inputs"] as? [[String: Any]] ?? [])
            .map { item -> (String, [String: Any]) in
                guard let name = item["name"] as? String else { throw ReleaseError.invalid("provenance input") }
                return (name, item)
            })
        // L05C: the Mac uses Apple's vminit image; Linux builds vminitd from
        // the same containerization source (the image is arm64 only).
        guard let vminit = inputsByName[ReleaseConstants.vminitInput]?["sha256"] as? String,
              let ubuntu = inputsByName["ubuntu-base-image"]?["reference"] as? String else {
            throw ReleaseError.invalid("provenance lacks the vminit or Ubuntu base pins")
        }
        let evidence = try ReleaseFiles.sha256(provenanceURL)

        let output = inputs.output.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw ReleaseError.invalid("\(output.path) already exists")
        }
        for path in ["", "bundles", "bundles/sha256", "licenses", ".staging"]
            + (inputs.includeFull ? ["catalogs", "catalogs/sha256"] : []) {
            try ReleaseFiles.directory(output.appendingPathComponent(path))
        }
        let staging = output.appendingPathComponent(".staging")
        let leanControl: URL
        if let given = inputs.leanControl?.standardizedFileURL {
            guard (try? given.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                throw ReleaseError.invalid("lean control \(given.path) is not a regular file")
            }
            leanControl = given
        } else {
            leanControl = staging.appendingPathComponent("lean-control.ext4")
            try makeLeanControl(at: leanControl, tools: build.appendingPathComponent("guest-tools"))
        }

        let protocolMaximum = try Self.guestProtocolMaximum(build: build)
        let lean = try publishBundle(
            in: output, family: .lean, builder: ReleaseConstants.leanBuilder,
            transcript: inputs.leanTranscript, protocolMaximum: protocolMaximum,
            vminit: vminit, evidence: evidence, key: key, keyID: inputs.keyID,
            sources: [
                ("kernel", build.appendingPathComponent("lean/vmlinux.container")),
                ("init-filesystem", build.appendingPathComponent("lean/init.ext4")),
                ("base-filesystem", leanControl),
            ])
        var runtimes = ["lean": ReleaseIndex.Runtime(digest: lean.runtimeDigest, family: ReleaseConstants.leanBuilder)]
        var catalogs: [String: String] = [:]
        if inputs.includeFull {
            let full = try publishBundle(
                in: output, family: .full, builder: ReleaseConstants.fullFamily,
                transcript: inputs.fullTranscript, protocolMaximum: protocolMaximum,
                vminit: vminit, evidence: evidence, key: key, keyID: inputs.keyID,
                sources: [
                    ("kernel", build.appendingPathComponent("full/vmlinux-\(HostPlatform.hostArchitecture)")),
                    ("root-filesystem", build.appendingPathComponent("full/root-8192.ext4")),
                    ("package-lock", build.appendingPathComponent("full/package-lock.txt")),
                    ("control-base-filesystem", build.appendingPathComponent("lean/base.ext4")),
                    ("control-writable-template", build.appendingPathComponent("lean/writable.ext4")),
                ])
            let artifacts = Dictionary(uniqueKeysWithValues: full.artifacts.map { ($0.role, $0.sha256) })
            guard let root = artifacts["root-filesystem"], let lock = artifacts["package-lock"] else {
                throw ReleaseError.invalid("full bundle roles")
            }
            let catalog = CatalogManifest(
                catalogId: ReleaseConstants.catalogID, catalogVersion: 1, profile: .full,
                imageDigest: "sha256:\(root)", runtimeFamily: ReleaseConstants.fullFamily,
                resources: inputs.catalogResources,
                provenance: CatalogProvenance(sourceReference: ubuntu, packageLockSHA256: lock))
            let catalogData = try ReleaseJSON.encode(catalog)
            let catalogDigest = "sha256:" + ReleaseFiles.sha256(catalogData)
            let entry = output.appendingPathComponent("catalogs/sha256/\(catalogDigest.dropFirst(7))")
            try ReleaseFiles.directory(entry)
            try ReleaseFiles.write(catalogData, to: entry.appendingPathComponent("manifest.json"))
            try ReleaseFiles.write(try ReleaseSignature.sign(catalogData, key: key, keyID: inputs.keyID),
                                   to: entry.appendingPathComponent("signature.json"))
            runtimes["full"] = .init(digest: full.runtimeDigest, family: ReleaseConstants.fullFamily)
            catalogs[ReleaseConstants.catalogID] = catalogDigest
        }
        try FileManager.default.removeItem(at: staging)

        for profile in inputs.includeFull ? ["lean", "full"] : ["lean"] {
            let source = build.appendingPathComponent("content/licenses-\(profile).json")
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw ReleaseError.invalid("missing licence inventory \(source.lastPathComponent); run scripts/runtime_licenses.py")
            }
            try ReleaseFiles.write(Data(contentsOf: source),
                                   to: output.appendingPathComponent("licenses/\(profile).json"))
        }

        let index = ReleaseIndex(
            version: inputs.version, keyId: inputs.keyID, provenanceSHA256: evidence,
            runtimes: runtimes, catalogs: catalogs,
            files: try ReleaseFiles.listing(output))
        let indexData = try ReleaseJSON.encode(index)
        try ReleaseFiles.write(indexData, to: output.appendingPathComponent(ReleaseIndex.fileName))
        try ReleaseFiles.write(try ReleaseSignature.sign(indexData, key: key, keyID: inputs.keyID),
                               to: output.appendingPathComponent(ReleaseIndex.signatureName))
        return index
    }

    /// The content digest of a manifest: its canonical bytes with
    /// `runtimeDigest` set to the zero digest.
    public static func runtimeDigest(of manifest: RuntimeManifest) throws -> String {
        "sha256:" + ReleaseFiles.sha256(try ReleaseJSON.encode(manifest.withRuntimeDigest(ReleaseConstants.zeroDigest)))
    }

    /// R05B2: the guest protocol maximum a runtime build declares in its lean
    /// manifest (`guestProtocolMaximum`; 1.1: the runtime boots koala-init
    /// first), 1.0 when it declares none (every build before R05B2, and the
    /// Mac's). Major 1, minor 0 or 1 only.
    static func guestProtocolMaximum(build: URL) throws -> RuntimeProtocolVersion {
        let url = build.appendingPathComponent("lean/manifest.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["guestProtocolMaximum"] else {
            return .init(major: 1, minor: 0)
        }
        guard let fields = value as? [String: Any], fields.count == 2,
              let major = fields["major"] as? Int, let minor = fields["minor"] as? Int,
              major == 1, (0...1).contains(minor) else {
            throw ReleaseError.invalid("lean/manifest.json: guestProtocolMaximum must be {major: 1, minor: 0 or 1}")
        }
        return .init(major: Int64(major), minor: Int64(minor))
    }

    private static func publishBundle(
        in output: URL, family: RuntimeProfileFamily, builder: String, transcript: URL,
        protocolMaximum: RuntimeProtocolVersion,
        vminit: String, evidence: String, key: Curve25519.Signing.PrivateKey, keyID: String,
        sources: [(String, URL)]
    ) throws -> RuntimeManifest {
        var descriptors: [RuntimeArtifactDescriptor] = []
        for (role, source) in sources {
            descriptors.append(RuntimeArtifactDescriptor(
                role: role, sha256: try ReleaseFiles.sha256(source), sizeBytes: try ReleaseFiles.size(source)))
        }
        let draft = RuntimeManifest(
            runtimeDigest: ReleaseConstants.zeroDigest, profileFamily: family,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0), maximum: protocolMaximum,
                transcriptSHA256: try ReleaseFiles.sha256(transcript)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3", service: "com.apple.containerization.sandbox.v3",
                port: 1024, commit: ReleaseConstants.adapterCommit,
                artifactDigest: "sha256:\(vminit)", evidenceSHA256: evidence),
            artifacts: descriptors, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: HostPlatform.workerMechanism, requiresProfileDigest: true),
            filesystemBuilder: builder)
        let manifest = draft.withRuntimeDigest(try runtimeDigest(of: draft))
        let data = try ReleaseJSON.encode(manifest)
        let bundle = output.appendingPathComponent("bundles/sha256/\(manifest.runtimeDigest.dropFirst(7))")
        try ReleaseFiles.directory(bundle)
        try ReleaseFiles.directory(bundle.appendingPathComponent("blobs"))
        try ReleaseFiles.directory(bundle.appendingPathComponent("blobs/sha256"))
        for ((_, source), descriptor) in zip(sources, descriptors) {
            try ReleaseFiles.clone(source, to: bundle.appendingPathComponent("blobs/sha256/\(descriptor.sha256)"))
        }
        try ReleaseFiles.write(data, to: bundle.appendingPathComponent("manifest.json"))
        try ReleaseFiles.write(try ReleaseSignature.sign(data, key: key, keyID: keyID),
                               to: bundle.appendingPathComponent("signature.json"))
        return manifest
    }

    /// The lean control filesystem: busybox (also as /bin/sh) and the guest
    /// agents, as the C11 fixture built it.
    static func makeLeanControl(at target: URL, tools: URL) throws {
        let formatter = try EXT4.Formatter(FilePath(target.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        let busybox = tools.appendingPathComponent("busybox")
        for (path, source) in [
            ("/bin/busybox", busybox), ("/bin/sh", busybox),
            ("/usr/local/sbin/koala-exec-status", tools.appendingPathComponent("koala-exec-status")),
            ("/usr/local/sbin/koala-transfer", tools.appendingPathComponent("koala-transfer")),
        ] {
            guard let stream = InputStream(url: source) else { throw ReleaseError.invalid("missing \(source.path)") }
            stream.open(); defer { stream.close() }
            guard stream.streamStatus != .error else { throw ReleaseError.invalid("cannot read \(source.path)") }
            try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close()
        guard chmod(target.path, 0o600) == 0 else { throw ReleaseError.invalid("chmod lean control") }
    }
}

extension RuntimeManifest {
    func withRuntimeDigest(_ digest: String) -> RuntimeManifest {
        RuntimeManifest(
            schemaVersion: schemaVersion, runtimeDigest: digest, platform: platform,
            profileFamily: profileFamily, koalaGuestProtocol: koalaGuestProtocol,
            upstreamAdapter: upstreamAdapter, deviceProfileMajor: deviceProfileMajor,
            artifacts: artifacts, operations: operations, sandboxCompatibility: sandboxCompatibility,
            filesystemBuilder: filesystemBuilder, reservedHostServices: reservedHostServices)
    }
}
