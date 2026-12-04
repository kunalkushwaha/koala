import KoalaSystem
import Foundation
import KoalaBroker
import KoalaClient
import KoalaConfiguration
import KoalaInstall
#if !canImport(Darwin)
import KoalaHTTPClient
#endif

// W15: the templates published in the Homebrew tap. `koala template update`
// fetches them only when asked, and keeps them only if the release key of
// this koala signed their index. Every template lookup then uses a
// downloaded template when its version is higher than the built-in's.

private struct UpdateFailure: Error { let message: String }

private func message(_ error: Error) -> String {
    switch error {
    case let error as ConfigurationError: return error.message
    case let error as UpdateFailure: return error.message
    default: return "\(error)"
    }
}

/// The keys of the release this koala runs from (its install.json), or nil
/// for a development build.
func releaseTrust() -> [String: Data]? {
    let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
    guard let prefix = InstallPayload.prefix(ofExecutable: executable),
          let payload = try? InstallPayload.load(prefix: prefix) else { return nil }
    let trust = payload.manifest.trust.compactMapValues { Data(base64Encoded: $0) }
    return trust.isEmpty ? nil : trust
}

/// The template each name means: built in, or downloaded and newer.
struct TemplateCatalog: Sendable {
    let vm: [String: (template: VMTemplate, downloaded: Bool)]
    let policy: [String: (template: PolicyTemplate, downloaded: Bool)]

    /// Read once per command. A cache that fails its checks is ignored, with
    /// a warning; a development build uses its built-ins only.
    static let current = load()

    private static func load() -> TemplateCatalog {
        var vm: [String: VMTemplate] = [:], policy: [String: PolicyTemplate] = [:]
        if let trust = releaseTrust() {
            do {
                if let snapshot = try TemplateMirror(trust: trust).load() {
                    vm = try snapshot.parsed(.vm, VMTemplate.parse) { ($0.name, $0.version) }.templates
                    policy = try snapshot.parsed(.policy, PolicyTemplate.parse) { ($0.name, $0.version) }.templates
                }
            } catch {
                var reason = message(error)
                if reason.hasSuffix(".") { reason.removeLast() }
                say("koala: ignoring the downloaded templates (\(TerminalText.escape(reason))); "
                    + "koala template update downloads them again")
                vm = [:]; policy = [:]
            }
        }
        return TemplateCatalog(
            vm: TemplatePrecedence.choose(builtIn: VMTemplate.builtIn, downloaded: vm) { $0.version },
            policy: TemplatePrecedence.choose(builtIn: PolicyTemplate.builtIn, downloaded: policy) { $0.version })
    }
}

/// Where `koala template update` reads from: https, http on this computer
/// only (loopback), or a local folder. Requests are bounded, send no
/// credentials or cookies, and don't follow redirects.
private struct TemplateSource {
    static let standard = "https://raw.githubusercontent.com/kunalkushwaha/homebrew-koala/main/"
    let base: URL

    init(_ text: String) throws {
        let usage = "--source takes https://…, http://127.0.0.1… (\(CLIHelp.thisHost) only) or file:///…"
        guard let url = URL(string: text.hasSuffix("/") ? text : text + "/"), let scheme = url.scheme?.lowercased(),
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else {
            throw UpdateFailure(message: usage)
        }
        let host = url.host?.lowercased() ?? ""
        switch scheme {
        case "https" where !host.isEmpty: break
        case "http" where ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host): break
        case "http": throw UpdateFailure(message: "an http:// source must be on \(CLIHelp.thisHost) (127.0.0.1, ::1 or localhost); "
                                          + "use https://")
        case "file" where host.isEmpty || host == "localhost": break
        default: throw UpdateFailure(message: usage)
        }
        base = url
    }

    var display: String { base.isFileURL ? base.path : base.absoluteString }

    func fetch(_ relative: String, maximumBytes: Int) async throws -> Data {
        let url = base.appendingPathComponent(relative)
        if url.isFileURL {
            do { return try TemplateMirror.readFile(url.path, maximumBytes: maximumBytes) }
            catch { throw UpdateFailure(message: "\(relative): \(message(error))") }
        }
        let larger = UpdateFailure(message: "\(relative): larger than \(maximumBytes) bytes")
        func status(_ code: Int) -> UpdateFailure {
            UpdateFailure(message: "\(relative): HTTP \(code)" + ((300...399).contains(code) ? " (redirects are not followed)" : ""))
        }
        #if !canImport(Darwin)
        // C66: Koala's Linux HTTP client (as the registry and the broker): the
        // system trust store for https, plain http only to loopback (init
        // refuses any other http host), HTTPS_PROXY, no redirects followed.
        let https = url.scheme?.lowercased() == "https"
        do {
            switch try await HTTPGet.fetch(url, maximumBytes: maximumBytes, trust: https ? .system(additionalRoots: []) : nil,
                                           allowPlainHTTP: !https, timeout: 30) {
            case .ok(let data): return data
            case .status(let code): throw status(code)
            }
        } catch let error as UpdateFailure {
            throw error
        } catch HTTPGet.Failure.tooLarge {
            throw larger
        } catch let error as HTTPExchange.Failure {
            throw UpdateFailure(message: "\(relative): \(Self.reason(error))")
        }
        #else
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        do {
            let (bytes, response) = try await Self.session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateFailure(message: "\(relative): not an HTTP response") }
            guard http.statusCode == 200 else { throw status(http.statusCode) }
            guard http.expectedContentLength <= Int64(maximumBytes) else { throw larger }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                guard data.count <= maximumBytes else { throw larger }
            }
            return data
        } catch let error as UpdateFailure {
            throw error
        } catch {
            throw UpdateFailure(message: "\(relative): \(error.localizedDescription)")
        }
        #endif
    }

    #if !canImport(Darwin)
    /// One clause for a failed Linux fetch.
    static func reason(_ failure: HTTPExchange.Failure) -> String {
        switch failure {
        case .connect(let why): return "can't connect (\(why))"
        case .tls(let why): return "the TLS connection failed (\(why))"
        case .timeout: return "timed out after 30 seconds"
        case .truncated: return "the connection closed before the end of the response"
        case .malformed: return "not an HTTP response"
        case .cancelled: return "cancelled"
        case .refusedURL: return "not an https:// address"
        }
    }
    #endif

    #if canImport(Darwin)
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    #endif
}

extension Runner {
    /// W15: `koala template update [--source URL] [--json]`. Everything is
    /// checked before anything is kept: the signature, the index, its
    /// serial, each file's hash, and each template's name and version.
    /// Ctrl-C cancels the downloads.
    func templateUpdate() async -> Int32 {
        guard let trust = releaseTrust() else {
            say("koala: template update needs a released koala (Homebrew or a release archive), whose release key "
                + "checks the templates; this one is a development build")
            return 1
        }
        let mirror = TemplateMirror(trust: trust)
        let source: TemplateSource
        do { source = try TemplateSource(command.source ?? TemplateSource.standard) } catch {
            say("koala: template update refused; nothing changed: \(TerminalText.escape(message(error)))")
            return 1
        }
        let download = Task { () throws -> TemplateMirror.Snapshot in
            let indexData = try await source.fetch(TemplateIndex.indexPath, maximumBytes: TemplateIndex.maximumBytes)
            let signature = try await source.fetch(TemplateIndex.signaturePath,
                                                   maximumBytes: TemplateIndex.maximumSignatureBytes)
            let index = try mirror.verifyFetched(index: indexData, signature: signature)
            var files: [TemplateIndex.Entry: Data] = [:]
            for entry in index.entries {
                try Task.checkCancellation()
                files[entry] = try await source.fetch(entry.path, maximumBytes: TemplateIndex.maximumFileBytes)
            }
            return try TemplateMirror.Snapshot(index: index, indexData: indexData, signature: signature, files: files)
        }
        let watcher = Task {
            while !Task.isCancelled {
                if interrupt.raised { download.cancel(); return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { watcher.cancel() }
        let snapshot: TemplateMirror.Snapshot
        var skipped: [(entry: TemplateIndex.Entry, reason: String)] = []
        do {
            snapshot = try await download.value
            guard !interrupt.raised else { throw CancellationError() }
            skipped += try snapshot.parsed(.vm, VMTemplate.parse) { ($0.name, $0.version) }.skipped
            skipped += try snapshot.parsed(.policy, PolicyTemplate.parse) { ($0.name, $0.version) }.skipped
            try mirror.store(snapshot)
        } catch {
            if interrupt.raised {
                say("koala: template update interrupted; nothing changed")
                return 130
            }
            say("koala: template update refused; nothing changed: \(TerminalText.escape(message(error)))")
            return 1
        }

        let unread = Set(skipped.map(\.entry))
        let kept = snapshot.index.entries.filter { !unread.contains($0) }
        func builtIn(_ entry: TemplateIndex.Entry) -> Int? {
            entry.kind == .vm ? VMTemplate.builtIn[entry.name]?.version : PolicyTemplate.builtIn[entry.name]?.version
        }
        if command.json {
            emit(jsonText([
                "source": source.display, "serial": snapshot.index.serial, "keyId": snapshot.index.keyID,
                "templates": kept.map { entry -> [String: Any] in
                    ["kind": entry.kind.rawValue, "name": entry.name, "version": entry.version,
                     "builtInVersion": builtIn(entry).map { $0 as Any } ?? NSNull(),
                     "used": builtIn(entry).map { entry.version > $0 } ?? true]
                },
                "skipped": skipped.map { ["kind": $0.entry.kind.rawValue, "name": $0.entry.name,
                                          "version": $0.entry.version, "reason": $0.reason] },
            ]))
            return 0
        }
        emit("updated the templates from \(TerminalText.escape(source.display))")
        emit("serial \(snapshot.index.serial), signed by \(TerminalText.escape(snapshot.index.keyID))")
        for entry in kept {
            let relation: String
            switch builtIn(entry) {
            case nil: relation = "new"
            case let version? where entry.version > version: relation = "replaces built-in v\(version)"
            case let version? where entry.version == version: relation = "same as built-in"
            case let version?: relation = "built-in v\(version) is newer, and is used"
            }
            emit("  \(entry.kind.rawValue) \(entry.name) v\(entry.version): \(relation)")
        }
        for (entry, reason) in skipped {
            TemplateText.skipped(kind: entry.kind.rawValue, name: entry.name, version: entry.version,
                                 declared: TemplateText.declaredFormat(snapshot.files[entry]),
                                 readable: entry.kind == .vm ? VMTemplate.format : PolicyTemplate.format,
                                 builtIn: builtIn(entry), reason: reason).forEach(emit)
        }
        return 0
    }
}
