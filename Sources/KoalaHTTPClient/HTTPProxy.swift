#if !canImport(Darwin)
import Foundation

/// L06G2: the HTTPS proxy for Koala's Linux HTTP clients (the registry, the
/// broker's relay and its token minting), from the environment as Linux
/// tools read it (macOS's URLSession takes the system's proxy settings).
/// `HTTPS_PROXY` (or `https_proxy`) is an `http://[user:password@]host:port`
/// proxy that HTTPS goes through with `CONNECT`; `NO_PROXY` (or `no_proxy`)
/// lists hosts and domains that go direct (`*` for all). Plain http is
/// never proxied: the broker allows it only to loopback.
public struct HTTPProxy: Equatable, Sendable {
    public let host: String
    public let port: Int
    /// `Basic …` when the proxy URL carries a user.
    public let authorization: String?
    public let bypass: [String]

    public enum Failure: Error, Equatable, Sendable { case invalid(String) }

    /// From `environment`: nil when no HTTPS proxy is set.
    public static func from(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> HTTPProxy? {
        guard let text = environment["HTTPS_PROXY"] ?? environment["https_proxy"],
              !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let bypass = (environment["NO_PROXY"] ?? environment["no_proxy"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return try HTTPProxy(url: text, bypass: bypass)
    }

    public init(url text: String, bypass: [String] = []) throws {
        guard let url = URL(string: text.contains("://") ? text : "http://" + text),
              url.scheme?.lowercased() == "http", let host = url.host, !host.isEmpty,
              url.path.isEmpty || url.path == "/", url.query == nil else {
            throw Failure.invalid("HTTPS_PROXY must be http://[user:password@]host:port")
        }
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        port = url.port ?? 80
        if let user = url.user {
            let credentials = (user.removingPercentEncoding ?? user) + ":" + ((url.password ?? "").removingPercentEncoding ?? "")
            authorization = "Basic " + Data(credentials.utf8).base64EncodedString()
        } else {
            authorization = nil
        }
        self.bypass = bypass
    }

    /// Whether `host` goes through the proxy: not when `NO_PROXY` names it,
    /// a domain it is in (`example.com` or `.example.com`), or `*`.
    public func applies(to host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        for entry in bypass {
            if entry == "*" { return false }
            let domain = entry.hasPrefix(".") ? String(entry.dropFirst()) : entry
            if name == domain || name.hasSuffix("." + domain) { return false }
        }
        return true
    }

    /// The tunnel request for `host:port`.
    func connectRequest(host: String, port: Int) -> String {
        let target = (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
        var request = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n"
        if let authorization { request += "Proxy-Authorization: \(authorization)\r\n" }
        return request + "\r\n"
    }
}
#endif
