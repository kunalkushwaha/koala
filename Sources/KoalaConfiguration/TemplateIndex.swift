import Crypto
import KoalaSystem
import Foundation
import KoalaCore

/// W15: the signed index of the templates published in the Homebrew tap.
/// `templates/index.json` is canonical JSON, signed in R01B's envelope
/// (`templates/index.json.sig`) with the release key; each entry names a
/// file at `templates/KIND/NAME.json` and its SHA-256.
public struct TemplateIndex: Sendable, Equatable {
    public static let indexPath = "templates/index.json"
    public static let signaturePath = "templates/index.json.sig"
    public static let maximumBytes = 262_144
    public static let maximumSignatureBytes = 4_096
    public static let maximumFileBytes = 65_536
    public static let maximumEntries = 128

    public enum Kind: String, Sendable, CaseIterable {
        case vm, policy
    }

    public struct Entry: Sendable, Hashable {
        public let kind: Kind
        public let name: String
        public let version: Int
        public let sha256: String

        public init(kind: Kind, name: String, version: Int, sha256: String) {
            self.kind = kind; self.name = name; self.version = version; self.sha256 = sha256
        }

        /// `templates/KIND/NAME.json`, relative to the source.
        public var path: String { "templates/\(kind.rawValue)/\(name).json" }
    }

    public let serial: Int
    /// The trusted key that signed it.
    public let keyID: String
    public let entries: [Entry]

    /// The signature is checked first; only a signed index is parsed.
    public static func verify(index: Data, signature: Data, trust: [String: Data]) throws -> TemplateIndex {
        guard index.count <= maximumBytes else {
            throw ConfigurationError(code: "TEMPLATE_INDEX_INVALID", pointer: "",
                                     message: "The index is larger than \(maximumBytes) bytes.")
        }
        let keyID = try verifySignature(signature, payload: index, trust: trust)
        let (serial, entries) = try parse(index)
        return TemplateIndex(serial: serial, keyID: keyID, entries: entries)
    }

    /// A file's bytes against its entry.
    public static func check(_ data: Data, against entry: Entry) throws {
        guard data.count <= maximumFileBytes else {
            throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "",
                                     message: "\(entry.path) is larger than \(maximumFileBytes) bytes.")
        }
        guard sha256(data) == entry.sha256 else {
            throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "",
                                     message: "\(entry.path) does not match the index's sha256.")
        }
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: The signature (R01B's envelope)

    private struct Envelope: Codable {
        let schemaVersion: Int
        let algorithm: String
        let keyId: String
        let payloadSHA256: String
        let signatureBase64: String
    }

    /// Returns the key ID. The envelope must be canonical, exactly as
    /// `koala-runtime` writes it.
    static func verifySignature(_ envelope: Data, payload: Data, trust: [String: Data]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // S02A2C: the envelope arrives from the tap and is decoded before the
        // signature is checked, so its nesting is bounded first.
        guard envelope.count <= maximumSignatureBytes, (try? BoundedJSON.object(envelope)) != nil,
              let parsed = try? JSONDecoder().decode(Envelope.self, from: envelope),
              parsed.schemaVersion == 1, parsed.algorithm == "ed25519",
              (try? encoder.encode(parsed)) == envelope,
              let signature = Data(base64Encoded: parsed.signatureBase64) else {
            throw untrusted("The index's signature is not a valid signature envelope.")
        }
        guard parsed.payloadSHA256 == sha256(payload) else {
            throw untrusted("The index changed after it was signed.")
        }
        guard let raw = trust[parsed.keyId],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: payload) else {
            throw untrusted("The index is not signed by a key this koala trusts.")
        }
        return parsed.keyId
    }

    private static func untrusted(_ message: String) -> ConfigurationError {
        ConfigurationError(code: "TEMPLATE_INDEX_UNTRUSTED", pointer: "", message: message)
    }

    // MARK: Parsing

    static func parse(_ data: Data) throws -> (serial: Int, entries: [Entry]) {
        let root: JSONNode
        do { root = try StrictJSONDocument.parse(data, maximumBytes: maximumBytes, maximumDepth: 8).root }
        catch StrictJSONDocumentError.duplicateKey(let pointer) { throw invalid(pointer, "Duplicate key.") }
        catch StrictJSONDocumentError.invalid(let pointer) { throw invalid(pointer, "Not valid JSON.") }
        catch { throw invalid("", "Not valid UTF-8 JSON.") }
        guard case .object(let fields) = root, Set(fields.keys) == ["schemaVersion", "serial", "templates"] else {
            throw invalid("", "The index has exactly schemaVersion, serial and templates.")
        }
        guard case .integer(1)? = fields["schemaVersion"] else {
            throw invalid("/schemaVersion", "The schema version must be 1.")
        }
        guard case .integer(let serial)? = fields["serial"], (1...Int64(Int32.max)).contains(serial) else {
            throw invalid("/serial", "The serial is an integer from 1 to \(Int32.max).")
        }
        guard case .array(let items)? = fields["templates"], items.count <= maximumEntries else {
            throw invalid("/templates", "The templates are a list of at most \(maximumEntries).")
        }
        var entries: [Entry] = [], seen: Set<String> = []
        for (offset, item) in items.enumerated() {
            let pointer = "/templates/\(offset)"
            guard case .object(let entry) = item, Set(entry.keys) == ["kind", "name", "version", "path", "sha256"] else {
                throw invalid(pointer, "An entry has exactly kind, name, version, path and sha256.")
            }
            guard case .string(let text)? = entry["kind"], let kind = Kind(rawValue: text) else {
                throw invalid(pointer + "/kind", "The kind is vm or policy.")
            }
            guard case .string(let name)? = entry["name"], validName(name) else {
                throw invalid(pointer + "/name", "A name is 1-64 lower-case letters, digits, '.', '_' or '-', "
                              + "starting with a letter or digit.")
            }
            guard case .integer(let version)? = entry["version"], (1...10_000).contains(version) else {
                throw invalid(pointer + "/version", "The version is an integer from 1 to 10000.")
            }
            guard case .string(let digest)? = entry["sha256"], digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw invalid(pointer + "/sha256", "The sha256 is 64 lower-case hex digits.")
            }
            let parsed = Entry(kind: kind, name: name, version: Int(version), sha256: digest)
            guard case .string(let path)? = entry["path"], path == parsed.path else {
                throw invalid(pointer + "/path", "The path must be \(parsed.path).")
            }
            guard seen.insert(path).inserted else {
                throw invalid(pointer, "The \(kind.rawValue) template \(name) is listed twice.")
            }
            entries.append(parsed)
        }
        return (Int(serial), entries)
    }

    /// `^[a-z0-9][a-z0-9._-]{0,63}$`: a file name, never `.` or `..`.
    static func validName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func allowed(_ byte: UInt8) -> Bool { (97...122).contains(byte) || (48...57).contains(byte) }
        guard (1...64).contains(bytes.count), allowed(bytes[0]) else { return false }
        return bytes.allSatisfy { allowed($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-") }
    }

    private static func invalid(_ pointer: String, _ message: String) -> ConfigurationError {
        ConfigurationError(code: "TEMPLATE_INDEX_INVALID", pointer: pointer, message: message)
    }
}

/// W15: the verified copy of the published templates that `koala template
/// update` keeps, in `~/Library/Application Support/Koala/templates`:
/// `index.json`, `index.json.sig`, `vm/NAME.json` and `policy/NAME.json`.
/// It is checked again (signature, hashes) every time it is read.
public struct TemplateMirror: Sendable {
    public let directory: URL
    public let trust: [String: Data]

    public init(directory: URL = TemplateMirror.standardDirectory, trust: [String: Data]) {
        self.directory = directory; self.trust = trust
    }

    public static var standardDirectory: URL {
        #if os(Linux)
        // L21 (#509): `$XDG_DATA_HOME/koala/templates` on Linux.
        UserDataDirectory.koala().appendingPathComponent("templates", isDirectory: true)
        #else
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Koala/templates", isDirectory: true)
        #endif
    }

    /// A signed index and the bytes of every file it lists, each matching
    /// its entry.
    public struct Snapshot: Sendable {
        public let index: TemplateIndex
        public let indexData: Data
        public let signature: Data
        public let files: [TemplateIndex.Entry: Data]

        public init(index: TemplateIndex, indexData: Data, signature: Data, files: [TemplateIndex.Entry: Data]) throws {
            for entry in index.entries {
                guard let data = files[entry] else {
                    throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "", message: "\(entry.path) is missing.")
                }
                try TemplateIndex.check(data, against: entry)
            }
            self.index = index; self.indexData = indexData; self.signature = signature; self.files = files
        }

        /// The templates of `kind` that this koala can read, by name. A file
        /// that doesn't parse is skipped, with the reason: it may be a newer
        /// format. One that parses with another name or version than its
        /// entry means the publication is wrong, and throws.
        public func parsed<T>(_ kind: TemplateIndex.Kind, _ parse: (Data) throws -> T,
                              identity: (T) -> (name: String, version: Int))
            throws -> (templates: [String: T], skipped: [(entry: TemplateIndex.Entry, reason: String)]) {
            var templates: [String: T] = [:], skipped: [(entry: TemplateIndex.Entry, reason: String)] = []
            for entry in index.entries where entry.kind == kind {
                let template: T
                do { template = try parse(files[entry] ?? Data()) } catch {
                    skipped.append((entry, "\(error)")); continue
                }
                let (name, version) = identity(template)
                guard name == entry.name, version == entry.version else {
                    throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "",
                                             message: "\(entry.path) is \(name) v\(version), not v\(entry.version) as the index says.")
                }
                templates[name] = template
            }
            return (templates, skipped)
        }
    }

    /// The cache, verified again; nil when there is none.
    public func load() throws -> Snapshot? {
        guard try present() else { return nil }
        let indexData = try read("index.json", TemplateIndex.maximumBytes)
        let signature = try read("index.json.sig", TemplateIndex.maximumSignatureBytes)
        let index = try TemplateIndex.verify(index: indexData, signature: signature, trust: trust)
        var files: [TemplateIndex.Entry: Data] = [:]
        for entry in index.entries {
            files[entry] = try read("\(entry.kind.rawValue)/\(entry.name).json", TemplateIndex.maximumFileBytes)
        }
        return try Snapshot(index: index, indexData: indexData, signature: signature, files: files)
    }

    /// A fetched index, before any file is fetched: the signature, the
    /// index, and a serial not lower than the cached one's.
    public func verifyFetched(index: Data, signature: Data) throws -> TemplateIndex {
        let fetched = try TemplateIndex.verify(index: index, signature: signature, trust: trust)
        if let cached = cachedSerial(), fetched.serial < cached {
            throw ConfigurationError(code: "TEMPLATE_INDEX_OLDER", pointer: "/serial",
                                     message: "The index (serial \(fetched.serial)) is older than the one already "
                                     + "downloaded (serial \(cached)).")
        }
        return fetched
    }

    /// The serial of the cached index, if it is there and signed.
    public func cachedSerial() -> Int? {
        guard (try? present()) == true,
              let indexData = try? read("index.json", TemplateIndex.maximumBytes),
              let signature = try? read("index.json.sig", TemplateIndex.maximumSignatureBytes) else { return nil }
        return (try? TemplateIndex.verify(index: indexData, signature: signature, trust: trust))?.serial
    }

    /// Writes the snapshot to a private staging directory beside the cache,
    /// then swaps it in. A failure leaves the cache as it was.
    public func store(_ snapshot: Snapshot) throws {
        let parent = directory.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw failure("cannot create \(parent.path)") }
        let staging = parent.appendingPathComponent(".templates-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try makeDirectory(staging)
        for kind in TemplateIndex.Kind.allCases { try makeDirectory(staging.appendingPathComponent(kind.rawValue)) }
        try write(snapshot.indexData, staging.appendingPathComponent("index.json"))
        try write(snapshot.signature, staging.appendingPathComponent("index.json.sig"))
        for (entry, data) in snapshot.files {
            try write(data, staging.appendingPathComponent("\(entry.kind.rawValue)/\(entry.name).json"))
        }
        if try present() {
            // Atomic: the old cache ends up in `staging`, which is removed.
            guard exchangePaths(staging.path, directory.path) == 0 else {
                throw failure("cannot replace \(directory.path): errno \(errno)")
            }
        } else {
            guard rename(staging.path, directory.path) == 0 else {
                throw failure("cannot create \(directory.path): errno \(errno)")
            }
        }
    }

    // MARK: Files

    /// Whether the cache directory exists; it must be a directory this user
    /// owns, not a link.
    private func present() throws -> Bool {
        var status = stat()
        guard lstat(directory.path, &status) == 0 else {
            if errno == ENOENT { return false }
            throw failure("cannot read \(directory.path): errno \(errno)")
        }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid() else {
            throw failure("\(directory.path) is not a directory of yours")
        }
        return true
    }

    private func read(_ relative: String, _ maximumBytes: Int) throws -> Data {
        do { return try Self.readFile(directory.appendingPathComponent(relative).path, maximumBytes: maximumBytes) }
        catch { throw failure("\(relative): \((error as? ConfigurationError)?.message ?? "\(error)")") }
    }

    /// A regular file of at most `maximumBytes`, without following a link.
    public static func readFile(_ path: String, maximumBytes: Int) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "",
                                     message: errno == ENOENT ? "missing" : "cannot open (errno \(errno))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "", message: "not a regular file")
        }
        guard status.st_size <= maximumBytes,
              let data = try? handle.read(upToCount: maximumBytes + 1) ?? Data(), data.count <= maximumBytes else {
            throw ConfigurationError(code: "TEMPLATE_FILE_INVALID", pointer: "",
                                     message: "larger than \(maximumBytes) bytes")
        }
        return data
    }

    private func makeDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw failure("cannot create \(url.path): errno \(errno)") }
    }

    private func write(_ data: Data, _ url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw failure("cannot create \(url.path): errno \(errno)") }
        defer { close(descriptor) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = LibC.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { throw failure("cannot write \(url.path): errno \(errno)") }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw failure("cannot write \(url.path): errno \(errno)") }
    }

    private func failure(_ message: String) -> ConfigurationError {
        ConfigurationError(code: "TEMPLATE_CACHE_INVALID", pointer: "", message: message)
    }
}

/// W15: which template a name means. A downloaded template is used when its
/// version is higher than the built-in's, or there is no built-in.
public enum TemplatePrecedence {
    public static func choose<T>(builtIn: [String: T], downloaded: [String: T], version: (T) -> Int)
        -> [String: (template: T, downloaded: Bool)] {
        var chosen = builtIn.mapValues { (template: $0, downloaded: false) }
        for (name, template) in downloaded where builtIn[name].map({ version(template) > version($0) }) ?? true {
            chosen[name] = (template, true)
        }
        return chosen
    }
}
