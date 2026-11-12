import Foundation

/// W19B: the host names a domain grant may name, by koala-net's rules (W19A):
/// lowercase letters, digits and `-`; labels of 1-63 characters not starting
/// or ending with `-`; at least two labels; at most 253 characters; a last
/// label with a letter, so an IPv4 literal is never a name. A wildcard is one
/// leading `*.` followed by at least two labels.
public enum DomainName {
    public static func isValidGrant(_ name: String) -> Bool {
        name.hasPrefix("*.") ? isHostName(String(name.dropFirst(2))) : isHostName(name)
    }

    public static func isHostName(_ name: String) -> Bool {
        guard (1...253).contains(name.utf8.count) else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2d })
            else { return false }
        }
        return labels.last!.utf8.contains { (0x61...0x7a).contains($0) }
    }

    /// W19B F1 (F4, the maintainer's decision on #462): koala-net's
    /// public-suffix rule, so a grant is refused before anything is created.
    /// A grant (exact or after `*.`) that is itself a public suffix gives
    /// "is a public suffix"; a wildcard with a suffix under it gives "covers a
    /// public suffix" (`*.amazonaws.com` covers `s3.amazonaws.com`); nil when
    /// the grant is fine. The PSL's ICANN and private sections both count.
    public static func publicSuffixProblem(_ grant: String) -> String? {
        let wildcard = grant.hasPrefix("*.")
        let name = wildcard ? String(grant.dropFirst(2)) : grant
        if PublicSuffixList.publicSuffix(name) == name { return "is a public suffix" }
        if wildcard && PublicSuffixList.hasRuleBelow(name) { return "covers a public suffix" }
        return nil
    }

    /// koala-net's bound on name-and-port pairs (W19A).
    public static let maximumPairs = 256
    /// At most this many domain grants in one spec.
    public static let maximumGrants = 64
}
