import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if !canImport(Darwin)
import KoalaHTTPClient
#endif
#if canImport(Security)
import Security
/// The key a GitHub App's JWT is signed with (L01B3: swift-crypto RSA on Linux).
public typealias GitHubAppSigningKey = SecKey
#else
import _CryptoExtras
public typealias GitHubAppSigningKey = _RSA.Signing.PrivateKey
#endif

// B01C1, C28B: the `github-app` minter kind. The broker holds a GitHub App's private
// key, signs a short JWT with it, mints one-hour installation tokens limited
// to the policy's repositories and permissions, and adds them to requests.
// Tokens stay in the broker's memory.

/// A GitHub App's private key, stored as base64 PKCS#1 DER (printable, as
/// broker credentials must be).
public enum GitHubAppKey {
    /// The value to store for `value`: a PEM key (PKCS#1 `RSA PRIVATE KEY` or
    /// PKCS#8 `PRIVATE KEY`), or one already stored. Throws unless it is an
    /// RSA private key of at least 2048 bits.
    public static func normalize(_ value: [UInt8]) throws -> [UInt8] {
        let text = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var der: [UInt8]
        if text.hasPrefix("-----BEGIN ") {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.count >= 3, let kind = ["RSA PRIVATE KEY", "PRIVATE KEY"].first(where: { lines[0] == "-----BEGIN \($0)-----" }),
                  lines[lines.count - 1] == "-----END \(kind)-----",
                  let body = Data(base64Encoded: lines.dropFirst().dropLast().joined())
            else { throw PolicyError("key: an unencrypted RSA private key in PEM (BEGIN RSA PRIVATE KEY or BEGIN PRIVATE KEY)") }
            der = [UInt8](body)
            if kind == "PRIVATE KEY" { der = try pkcs1(fromPKCS8: der) }
        } else {
            guard let body = Data(base64Encoded: text) else { throw PolicyError("key: a GitHub App's private key (PEM)") }
            der = [UInt8](body)
        }
        defer { wipe(&der) }
        _ = try privateKey(der: der)
        return Array(Data(der).base64EncodedString().utf8)
    }

    /// The key from its stored form.
    public static func privateKey(stored: [UInt8]) throws -> GitHubAppSigningKey {
        guard let body = Data(base64Encoded: Data(stored)) else { throw PolicyError("key: not a stored GitHub App key") }
        var der = [UInt8](body)
        defer { wipe(&der) }
        return try privateKey(der: der)
    }

    static func privateKey(der: [UInt8]) throws -> GitHubAppSigningKey {
        #if canImport(Security)
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil),
              SecKeyGetBlockSize(key) * 8 >= 2048 else {
            throw PolicyError("key: not an RSA private key of at least 2048 bits")
        }
        return key
        #else
        // L01B3: refuses keys under 2048 bits itself.
        guard let key = try? _RSA.Signing.PrivateKey(derRepresentation: der), key.keySizeInBits >= 2048 else {
            throw PolicyError("key: not an RSA private key of at least 2048 bits")
        }
        return key
        #endif
    }

    /// PrivateKeyInfo (RFC 5208) → its RSAPrivateKey, for rsaEncryption only.
    static func pkcs1(fromPKCS8 der: [UInt8]) throws -> [UInt8] {
        let failure = PolicyError("key: a PKCS#8 key that is not RSA")
        var reader = DERReader(der)
        guard let outer = reader.read(tag: 0x30), reader.atEnd else { throw failure }
        var info = DERReader(outer)
        guard let version = info.read(tag: 0x02), version == [0], let algorithm = info.read(tag: 0x30),
              let octets = info.read(tag: 0x04) else { throw failure }
        var identifier = DERReader(algorithm)
        let rsaEncryption: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard identifier.read(tag: 0x06) == rsaEncryption else { throw failure }
        return octets
    }
}

/// A minimal DER reader: tag, definite length, contents.
struct DERReader {
    private let bytes: [UInt8]
    private var index = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var atEnd: Bool { index == bytes.count }

    mutating func read(tag: UInt8) -> [UInt8]? {
        guard index + 2 <= bytes.count, bytes[index] == tag else { return nil }
        var length = Int(bytes[index + 1])
        var start = index + 2
        if length & 0x80 != 0 {
            let count = length & 0x7f
            guard (1...3).contains(count), start + count <= bytes.count else { return nil }
            length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
            start += count
        }
        guard start + length <= bytes.count else { return nil }
        index = start + length
        return Array(bytes[start..<index])
    }
}

/// The JWT a GitHub App signs to mint installation tokens: RS256, issued a
/// minute in the past (clock drift), expiring after ten minutes at most.
public enum GitHubAppJWT {
    public static func make(appId: String, key: GitHubAppSigningKey, now: Double) throws -> String {
        let issuedAt = Int(now) - 60
        // A numeric App ID is a JSON number; a client ID is a string.
        let numeric = appId.utf8.allSatisfy { (0x30...0x39).contains($0) } && !appId.hasPrefix("0")
        let issuer = numeric ? appId : "\"\(appId)\""
        let input = base64url(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8)) + "."
            + base64url(Data("{\"iat\":\(issuedAt),\"exp\":\(issuedAt + 600),\"iss\":\(issuer)}".utf8))
        #if canImport(Security)
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)
            as Data? else { throw PolicyError("key: cannot sign") }
        #else
        // L01B3: RS256 is RSASSA-PKCS1-v1_5 over SHA-256.
        guard let signature = try? key.signature(for: Data(input.utf8), padding: .insecurePKCS1v1_5).rawRepresentation
        else { throw PolicyError("key: cannot sign") }
        #endif
        return input + "." + base64url(signature)
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// An installation token in memory, with its lifetime.
public struct MintedToken: Sendable {
    public let credential: BrokerCredential
    public let mintedAt: Double
    public let expiresAt: Double

    /// Used while more than a minute, and more than a fifth of its lifetime, is left.
    public func fresh(at now: Double) -> Bool {
        expiresAt - now > max(60, (expiresAt - mintedAt) * 0.2)
    }
}

public struct MintFailure: Error, Equatable {
    /// The upstream's HTTP status, or 0 when there was no usable answer.
    public let status: Int
    public let reason: String
}

/// One token per policy and minter. Requests for a token that is being
/// minted wait for that mint. A discard (policy change, disable, upstream 401)
/// drops the policy's tokens and bumps its generation, so a mint that started
/// before it is used once and not kept.
final class TokenCache: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: [String: MintedToken]] = [:]
    private var gates: [String: NSLock] = [:]
    private var generations: [String: Int] = [:]

    func token(policy: String, minter: String = "main", now: () -> Double,
               mint: () throws -> MintedToken) throws -> (token: MintedToken, minted: Bool) {
        let gate = lock.withLock { () -> NSLock in
            let id = policy + "\u{0}" + minter
            if let gate = gates[id] { return gate }
            let gate = NSLock(); gates[id] = gate; return gate
        }
        gate.lock()
        defer { gate.unlock() }
        let (cached, generation) = lock.withLock { (tokens[policy]?[minter], generations[policy, default: 0]) }
        if let cached, cached.fresh(at: now()) { return (cached, false) }
        let token = try mint()
        lock.withLock { if generations[policy, default: 0] == generation { tokens[policy, default: [:]][minter] = token } }
        return (token, true)
    }

    func discard(_ policy: String) {
        lock.withLock { tokens[policy] = nil; generations[policy, default: 0] += 1 }
    }
}

/// C28B: a minter's token request, as its policy configures it, on the
/// policy's origin (with its path prefix and pin), no redirects, a 10-second
/// limit and a 64 KiB answer at most. The kind supplies the signature.
enum Minting {
    static func mint(policy: BrokerPolicy, minter: BrokerPolicy.Minter, key: BrokerCredential, now: Double) throws -> MintedToken {
        guard let url = URL(string: policy.origin.text + minter.path) else {
            throw MintFailure(status: 0, reason: "bad_origin")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.httpMethod = minter.method
        request.httpShouldHandleCookies = false
        for (name, value) in minter.headers.sorted(by: { $0.key < $1.key }) { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("koala-broker", forHTTPHeaderField: "User-Agent")
        switch minter.kind {
        case .githubApp(let app):
            let jwt: String
            do {
                jwt = try GitHubAppJWT.make(appId: app.appId, key: try GitHubAppKey.privateKey(stored: key.raw), now: now)
            } catch { throw MintFailure(status: 0, reason: "bad_key") }
            request.setValue("Bearer " + jwt, forHTTPHeaderField: "Authorization")
            var scope: [String: Any] = [:]
            if let repositories = app.repositories { scope["repositories"] = repositories }
            if let permissions = app.permissions { scope["permissions"] = permissions }
            if !scope.isEmpty {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try? JSONSerialization.data(withJSONObject: scope, options: [.sortedKeys])
            }
        }
        let fetch = PinnedFetch(pin: policy.pinSHA256, limit: 64 * 1024)
        let (status, body) = fetch.run(request)
        guard status == minter.status else { throw MintFailure(status: status, reason: status == 0 ? "upstream_error" : "refused") }
        guard let object = try? BrokerJSON.object(Data(body)) as? [String: Any],
              let token = object[minter.tokenField] as? String, (8...4096).contains(token.utf8.count),
              let expiry = object[minter.expiresField] as? String,
              let expires = ISO8601DateFormatter().date(from: expiry)?.timeIntervalSince1970,
              expires - now >= 60, expires - now <= maxTokenLifetime(minter),
              let credential = try? BrokerCredential(Array(token.utf8))
        else { throw MintFailure(status: status, reason: "bad_answer") }
        return MintedToken(credential: credential, mintedAt: now, expiresAt: expires)
    }

    /// B01C1's two hours for GitHub (its tokens last one); a day at most.
    static func maxTokenLifetime(_ minter: BrokerPolicy.Minter) -> Double {
        switch minter.kind {
        case .githubApp: 7200
        }
    }
}

/// One request, synchronously, through an ephemeral session: the policy's
/// pin, no redirects, no cookies or caches, and a size limit.
final class PinnedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let pin: [UInt8]?
    private let limit: Int
    private let done = DispatchSemaphore(value: 0)
    private var body: [UInt8] = []
    private var status = 0
    private var failed = false

    init(pin: [UInt8]?, limit: Int) { self.pin = pin; self.limit = limit }

    func run(_ request: URLRequest) -> (status: Int, body: [UInt8]) {
        #if !canImport(Darwin)
        // L06D3b: on Linux, an HTTPExchange on this thread: the pin (or the
        // system trust store) checked in the handshake, the body bounded,
        // redirects never followed. Any failure is (0, []), as on macOS.
        guard let url = request.url, url.scheme == "https" else { return (0, []) }
        let exchange = HTTPExchange()
        defer { exchange.close() }
        let deadline = now() + request.timeoutInterval
        do {
            try exchange.start(method: request.httpMethod ?? "GET", url: url,
                               headers: (request.allHTTPHeaderFields ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) },
                               body: request.httpBody.map { [UInt8]($0) } ?? [],
                               trust: pin.map { .pinned(sha256: $0) } ?? .system(additionalRoots: []),
                               allowPlainHTTP: false, connectTimeout: .seconds(Int64(max(1, min(request.timeoutInterval, 30)))))
            while true {
                let remaining = deadline - now()
                guard remaining > 0 else { return (0, []) }
                switch try exchange.next(timeout: remaining) {
                case .head(let code, _): status = code
                case .body(let bytes):
                    body += bytes
                    if body.count > limit { return (0, []) }
                case .end: return (status, body)
                }
            }
        } catch {
            return (0, [])
        }
        #else
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        session.dataTask(with: request).resume()
        if done.wait(timeout: .now() + request.timeoutInterval + 5) == .timedOut { session.invalidateAndCancel(); return (0, []) }
        session.finishTasksAndInvalidate()
        queue.waitUntilAllOperationsAreFinished()
        return failed ? (0, []) : (status, body)
        #endif
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

#if canImport(Security)
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        guard let pin else { return completionHandler(.performDefaultHandling, nil) }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              Array(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == pin else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
#endif

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body += data
        if body.count > limit { failed = true; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { failed = true }
        done.signal()
    }
}
