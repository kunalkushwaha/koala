import Foundation

/// The platform's store for release signing keys (L05A): the Keychain on
/// macOS, owner-only key files on Linux. Both create a key once, never
/// overwrite one, and hand it out only as a value in memory.
#if canImport(Security)
public typealias ReleaseKeyStore = ReleaseKeychain
#else
public typealias ReleaseKeyStore = ReleaseKeyFiles
#endif

public enum ReleaseKeyError: Error, Equatable, CustomStringConvertible {
    case invalidKeyID
    case exists
    case notFound
    case invalidKey
    case approvalPending
    case accessDenied
    #if canImport(Security)
    case keychain(OSStatus)
    #else
    /// L05A: a key file or directory that is not private to the user.
    case unsafe(String)
    case file(String)
    #endif

    public var description: String {
        switch self {
        case .invalidKeyID: "key IDs are 1-64 characters: a-z, 0-9, '.', '-'"
        case .exists: "a release key with that ID already exists; it is never overwritten"
        case .notFound: "no release key with that ID in the \(Self.storeName)"
        case .invalidKey: "the \(Self.itemName) is not a 32-byte Ed25519 private key"
        case .approvalPending: "macOS is asking to allow access to the release key; approve the prompt, then retry"
        case .accessDenied: "access to the release key was denied"
        #if canImport(Security)
        case .keychain(let status): "keychain error \(status)"
        #else
        case .unsafe(let detail): "\(detail); nothing was changed (make it the user's own, mode 0700 for the directory, 0600 for keys)"
        case .file(let detail): detail
        #endif
        }
    }

    #if canImport(Security)
    static let storeName = "keychain", itemName = "keychain item"
    #else
    static let storeName = "key directory", itemName = "key file"
    #endif
}

enum ReleaseKeyID {
    static func isValid(_ keyID: String) -> Bool {
        (1...64).contains(keyID.utf8.count) && keyID.utf8.first.map({ (97...122).contains($0) || (48...57).contains($0) }) == true
            && keyID.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45
        }
    }
}
