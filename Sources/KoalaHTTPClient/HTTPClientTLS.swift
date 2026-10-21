#if !canImport(Darwin)
import Crypto
import Foundation
import Glibc
import NIOCore
import NIOSSL

/// L06C, L06D3b: how Koala's Linux HTTP clients (the registry transport and
/// the broker's upstream relay) verify a server, in one place.
/// - `system`: the system trust store and the server's name (with any extra
///   roots a test adds).
/// - `pinned`: the leaf certificate's SHA-256 must equal the pin, checked
///   inside the handshake of every connection; chain and name are not
///   checked, as on macOS (a pin replaces trust).
public enum HTTPClientTrust: Sendable {
    case system(additionalRoots: [NIOSSLCertificate])
    case pinned(sha256: [UInt8])
}

public enum HTTPClientTLS {
    /// A client context for `trust`. Closing waits at most 250 ms for the
    /// server's close_notify: responses end on HTTP's own framing.
    public static func context(_ trust: HTTPClientTrust) throws -> NIOSSLContext {
        var configuration = TLSConfiguration.makeClientConfiguration()
        switch trust {
        case .pinned:
            configuration.certificateVerification = .noHostnameVerification
        case .system(let roots):
            configuration.certificateVerification = .fullVerification
            if !roots.isEmpty { configuration.additionalTrustRoots = [.certificates(roots)] }
        }
        configuration.shutdownTimeout = .milliseconds(250)
        return try NIOSSLContext(configuration: configuration)
    }

    /// The handler for one connection to `host`. An IP address is never sent
    /// as SNI; NIOSSL then checks the certificate against the address.
    public static func handler(context: NIOSSLContext, trust: HTTPClientTrust, host: String) throws -> NIOSSLClientHandler {
        let serverName = isIPAddress(host) ? nil : host
        if case .pinned(let pin) = trust {
            return try NIOSSLClientHandler(context: context, serverHostname: serverName) { chain, promise in
                promise.succeed(leafMatches(chain, pin: pin) ? .certificateVerified : .failed)
            }
        }
        return try NIOSSLClientHandler(context: context, serverHostname: serverName)
    }

    public static func leafMatches(_ chain: [NIOSSLCertificate], pin: [UInt8]) -> Bool {
        guard let leaf = chain.first, let der = try? leaf.toDERBytes() else { return false }
        return Array(SHA256.hash(data: der)) == pin
    }

    public static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// A short reason for a TLS failure, not BoringSSL's error dump.
    public static func reason(_ error: any Error) -> String {
        let text = String(describing: error)
        if text.contains("CERTIFICATE_VERIFY_FAILED") {
            return "the certificate is not trusted, or does not match the pinned SHA-256"
        }
        if let extra = error as? NIOSSLExtraError, extra == .failedToValidateHostname {
            return "the certificate does not match the server's name"
        }
        if case NIOSSLError.uncleanShutdown = error { return "the connection was cut without a TLS close" }
        return "the handshake failed"
    }

    public static func isTLSError(_ error: any Error) -> Bool {
        error is NIOSSLError || error is NIOSSLExtraError || error is BoringSSLError
    }
}
#endif
