import Foundation

/// Rules shared by spec validation, the manager-to-worker bundle and the
/// worker (W06B1). Values are never inspected here.
public enum GuestSecretRules {
    public static let maximumEntries = 32
    public static let maximumValueBytes = 64 * 1024
    public static let maximumNameBytes = 128
    public static let maximumDestinationBytes = 4096
    /// Guest paths that belong to Koala's control plane.
    public static let reservedDestinations = [
        "/proc", "/sys", "/dev", "/run/koala-control", "/var/lib/koala", "/mnt/koala-host",
    ]

    /// The Keychain store's name rule (W06A): ASCII alphanumerics, `.`, `_`, `-`.
    public static func validName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumNameBytes, alphanumeric(bytes[0]) else {
            return false
        }
        return bytes.dropFirst().allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    /// A canonical absolute file path outside every reserved control path.
    public static func validDestination(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard path.hasPrefix("/"), path != "/", !path.hasSuffix("/"),
              bytes.count <= maximumDestinationBytes,
              !bytes.contains(where: { $0 < 0x20 || $0 == 0x7f }) else { return false }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 })
        else { return false }
        return !reservedDestinations.contains { reserved in
            path == reserved || path.hasPrefix(reserved + "/") || reserved.hasPrefix(path + "/")
        }
    }

    /// A POSIX variable name that Koala does not itself set.
    public static func validVariable(_ name: String) -> Bool {
        guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression) != nil
        else { return false }
        return name != "PATH" && !name.hasPrefix("KOALA_")
    }

    private static func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
