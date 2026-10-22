import Crypto
import KoalaSystem
import Foundation
import KoalaCore

/// R02A: a refusal or failure of `koala system install|uninstall`, with a
/// stable code for scripts and the harness.
public struct InstallError: Error, Equatable, CustomStringConvertible {
    public let code: String
    public let message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var description: String { "\(code): \(message)" }

    static func payload(_ message: String) -> InstallError { .init("INSTALL_PAYLOAD_INVALID", message) }
}

/// `PREFIX/share/koala/install.json`, written by the package script (R02B).
public struct InstallManifest: Equatable, Sendable {
    public let version: String
    /// Relative payload path → lowercase hex sha256.
    public let files: [String: String]
    /// `REGISTRY/REPOSITORY@sha256:…`, an R01C runtime release manifest.
    public let runtimeReference: String
    /// Key ID → base64 Ed25519 public key (the `koala-runtime key create` format).
    public let trust: [String: String]

    public init(version: String, files: [String: String], runtimeReference: String, trust: [String: String]) {
        self.version = version; self.files = files; self.runtimeReference = runtimeReference; self.trust = trust
    }

    public static func parse(_ data: Data) throws -> InstallManifest {
        guard data.count <= 1 << 20,
              let object = try? BoundedJSON.object(data) as? [String: Any] else {
            throw InstallError.payload("install.json is not a JSON object")
        }
        guard Set(object.keys) == ["schemaVersion", "version", "files", "runtime", "trust"] else {
            throw InstallError.payload("install.json has unexpected or missing fields")
        }
        guard object["schemaVersion"] as? Int == 1 else { throw InstallError.payload("install.json schemaVersion") }
        guard let version = object["version"] as? String, validVersion(version) else {
            throw InstallError.payload("install.json version must be 1-64 of A-Z a-z 0-9 . _ - starting alphanumeric")
        }
        guard let files = object["files"] as? [String: String], !files.isEmpty,
              files.allSatisfy({ safeRelative($0.key) && isHexDigest($0.value) }) else {
            throw InstallError.payload("install.json files must map relative paths to sha256 hex")
        }
        guard let runtime = object["runtime"] as? [String: Any], Set(runtime.keys) == ["reference"],
              let reference = runtime["reference"] as? String, validReference(reference) else {
            throw InstallError.payload("install.json runtime.reference must be REGISTRY/REPOSITORY@sha256:DIGEST")
        }
        guard let trust = object["trust"] as? [String: String], !trust.isEmpty,
              trust.allSatisfy({ !$0.key.isEmpty && Data(base64Encoded: $0.value)?.count == 32 }) else {
            throw InstallError.payload("install.json trust must map key IDs to Ed25519 public keys")
        }
        return InstallManifest(version: version, files: files, runtimeReference: reference, trust: trust)
    }

    /// The version becomes a directory name under `ROOT/versions/`.
    public static func validVersion(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...64).contains(bytes.count), let first = bytes.first, alphanumeric(first) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_")
            || $0 == UInt8(ascii: "-") }
    }

    static func validReference(_ value: String) -> Bool {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].contains("/"), !parts[0].contains("://"),
              parts[1].hasPrefix("sha256:") else { return false }
        return isHexDigest(String(parts[1].dropFirst(7)))
    }

    static func safeRelative(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.isEmpty
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func isHexDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

/// The unpacked release archive or Homebrew keg that `koala` runs from.
public struct InstallPayload: Sendable {
    public static let manifestPath = "share/koala/install.json"
    public static let manager = "libexec/koala/koala-manager"
    /// C06A: an App Sandbox bundle, which a bare executable can't be.
    public static let networkHelper = "libexec/koala/KoalaNet.app"
    public static let extractorApp = "libexec/koala/KoalaImageExtractor.app"
    public static let workerEntitlements = "share/koala/entitlements/koala-worker.entitlements"
    public static let extractorEntitlements = "share/koala/entitlements/koala-image-extractor.entitlements"
    public static let networkEntitlements = "share/koala/entitlements/koala-net.entitlements"
    /// B01A2b: the App-Sandboxed credential broker. Optional, so archives
    /// without it still install; a payload has it only when both files are
    /// listed (and therefore hash-verified).
    public static let brokerApp = "libexec/koala/KoalaBroker.app"
    public static let brokerEntitlements = "share/koala/entitlements/koala-broker.entitlements"
    #if os(Linux)
    /// L06F2: the Linux payload: plain executables (no app bundles, no
    /// entitlements; integrity is `install.json`'s SHA-256s).
    public static let linuxNetworkHelper = "libexec/koala/koala-net"
    public static let linuxExtractor = "libexec/koala/koala-image-extractor"
    public static let linuxBroker = "libexec/koala/koala-broker"
    /// L07G2: the VM programs a Linux worker runs, staged beside the manager
    /// (where the worker looks for them). Optional until L09 packages them:
    /// a payload has them only when all three are listed.
    public static let linuxHypervisorTools = [
        "libexec/koala/cloud-hypervisor", "libexec/koala/virtiofsd", "libexec/koala/koala-confine",
    ]
    public static let requiredFiles = ["bin/koala", "bin/koala-transfer", manager, linuxNetworkHelper, linuxExtractor, "LICENSE"]
    #else
    public static let requiredFiles = [
        "bin/koala", "bin/koala-transfer", manager,
        networkHelper + "/Contents/Info.plist", networkHelper + "/Contents/MacOS/koala-net",
        extractorApp + "/Contents/Info.plist", extractorApp + "/Contents/MacOS/koala-image-extractor",
        workerEntitlements, extractorEntitlements, networkEntitlements, "LICENSE",
    ]
    #endif

    public let prefix: URL
    public let manifest: InstallManifest

    /// `PREFIX` for an executable at `PREFIX/bin/NAME`, after resolving
    /// symlinks (Homebrew links `bin/koala` into its keg).
    public static func prefix(ofExecutable path: String) -> URL? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let executable = URL(fileURLWithPath: String(cString: resolved))
        let bin = executable.deletingLastPathComponent()
        guard bin.lastPathComponent == "bin" else { return nil }
        return bin.deletingLastPathComponent()
    }

    public static func load(prefix: URL) throws -> InstallPayload {
        let url = prefix.appendingPathComponent(manifestPath)
        guard let data = try? readRegularFile(url) else {
            throw InstallError.payload("no \(manifestPath) under \(prefix.path); run koala from a release archive or Homebrew")
        }
        return InstallPayload(prefix: prefix, manifest: try InstallManifest.parse(data))
    }

    public func url(_ relative: String) -> URL { prefix.appendingPathComponent(relative) }

    public var hasBroker: Bool {
        #if os(Linux)
        return manifest.files[Self.linuxBroker] != nil
        #else
        return manifest.files[Self.brokerApp + "/Contents/MacOS/koala-broker"] != nil
            && manifest.files[Self.brokerApp + "/Contents/Info.plist"] != nil
            && manifest.files[Self.brokerEntitlements] != nil
        #endif
    }

    #if os(Linux)
    /// L07G2: the payload carries cloud-hypervisor, virtiofsd and
    /// koala-confine (all three listed).
    public var hasHypervisorTools: Bool {
        Self.linuxHypervisorTools.allSatisfy { manifest.files[$0] != nil }
    }
    #endif

    /// Every listed file is a regular file reached without symlinks, and
    /// matches its hash; every required file is listed.
    public func verify() throws {
        for required in Self.requiredFiles where manifest.files[required] == nil {
            throw InstallError.payload("install.json does not list \(required)")
        }
        #if os(Linux)
        // L07G2: all of the VM programs, or none (an older payload).
        let tools = Self.linuxHypervisorTools.filter { manifest.files[$0] != nil }
        guard tools.isEmpty || tools.count == Self.linuxHypervisorTools.count else {
            throw InstallError.payload("install.json lists only some of cloud-hypervisor, virtiofsd and koala-confine")
        }
        #endif
        for (relative, expected) in manifest.files.sorted(by: { $0.key < $1.key }) {
            var path = prefix.path
            for component in relative.split(separator: "/") {
                path += "/" + component
                var status = stat()
                guard lstat(path, &status) == 0 else { throw InstallError.payload("missing \(relative)") }
                guard status.st_mode & S_IFMT != S_IFLNK else {
                    throw InstallError.payload("\(relative) goes through a symlink")
                }
            }
            let observed = try Self.sha256(URL(fileURLWithPath: path))
            guard observed == expected else {
                throw InstallError.payload("\(relative) does not match install.json (sha256 \(observed))")
            }
        }
    }

    public static func sha256(_ url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw InstallError.payload("cannot open \(url.path)") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw InstallError.payload("\(url.path) is not a regular file")
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw InstallError.payload("read \(url.path): errno \(errno)") }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func readRegularFile(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw InstallError("INSTALL_FAILED", "cannot open \(url.path)") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= 1 << 20 else {
            throw InstallError("INSTALL_FAILED", "\(url.path) is not a small regular file")
        }
        return try handle.readToEnd() ?? Data()
    }
}
