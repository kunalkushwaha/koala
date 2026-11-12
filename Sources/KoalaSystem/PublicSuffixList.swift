import Foundation

/// W19B (F1): the public suffix list, as koala-net applies it (W19A F4), so
/// `koala create` refuses a grant the helper would refuse at start.
///
/// The table is `PublicSuffixTable` (generated from koala-net's copy of
/// golang.org/x/net/publicsuffix; `scripts/generate-publicsuffix-swift.py`).
/// The lookups below follow that package's `PublicSuffix` and koala-net's
/// `HasRuleBelow` step for step. Tests keep the two copies byte-identical and
/// check both against one shared fixture.
public enum PublicSuffixList {
    private static let text = decode(PublicSuffixTable.textBase64)
    private static let nodes = decode(PublicSuffixTable.nodesBase64)
    private static let children = decode(PublicSuffixTable.childrenBase64)
    private static let notFound = UInt32.max

    /// The embedded data files, for the tests that compare them with the Go copy.
    static var dataFiles: [String: [UInt8]] { ["text": text, "nodes": nodes, "children": children] }

    /// The public suffix of DOMAIN (lowercase, no leading or trailing dot):
    /// `co.uk` for `www.example.co.uk`; the last label when no rule matches.
    public static func publicSuffix(_ domain: String) -> String {
        let bytes = Array(domain.utf8)
        var lo: UInt32 = 0, hi = PublicSuffixTable.numTLD
        var end = bytes.count, suffix = bytes.count, wildcard = false
        loop: while true {
            let dot = lastDot(bytes, before: end)
            if wildcard { suffix = dot + 1 }
            if lo == hi { break }
            let f = find(bytes[(dot + 1)..<end], lo, hi)
            if f == notFound { break }
            var u = UInt32(truncatingIfNeeded: node(f) >> UInt64(PublicSuffixTable.nodesBitsTextOffset
                                                                   + PublicSuffixTable.nodesBitsTextLength))
            u >>= PublicSuffixTable.nodesBitsICANN
            u = child(u & mask(PublicSuffixTable.nodesBitsChildren))
            lo = u & mask(PublicSuffixTable.childrenBitsLo)
            u >>= PublicSuffixTable.childrenBitsLo
            hi = u & mask(PublicSuffixTable.childrenBitsHi)
            u >>= PublicSuffixTable.childrenBitsHi
            switch u & mask(PublicSuffixTable.childrenBitsNodeType) {
            case PublicSuffixTable.nodeTypeNormal: suffix = dot + 1
            case PublicSuffixTable.nodeTypeException: suffix = end + 1; break loop
            default: break
            }
            u >>= PublicSuffixTable.childrenBitsNodeType
            wildcard = u & mask(PublicSuffixTable.childrenBitsWildcard) != 0
            if dot == -1 { break }
            end = dot
        }
        if suffix == bytes.count {
            // No rule matched: the prevailing rule is "*".
            return String(decoding: bytes[(lastDot(bytes, before: bytes.count) + 1)...], as: UTF8.self)
        }
        return String(decoding: bytes[suffix...], as: UTF8.self)
    }

    /// Whether the list has a rule (ICANN or private) for a name strictly
    /// under DOMAIN: `*.domain`, or `x.domain` or deeper. True for
    /// `amazonaws.com` (`s3.amazonaws.com` is a suffix), false for `pypi.org`.
    public static func hasRuleBelow(_ domain: String) -> Bool {
        let bytes = Array(domain.utf8)
        var lo: UInt32 = 0, hi = PublicSuffixTable.numTLD, end = bytes.count
        while true {
            let dot = lastDot(bytes, before: end)
            if lo == hi { return false }
            let f = find(bytes[(dot + 1)..<end], lo, hi)
            if f == notFound { return false }
            var u = UInt32(truncatingIfNeeded: node(f) >> UInt64(PublicSuffixTable.nodesBitsTextOffset
                                                                   + PublicSuffixTable.nodesBitsTextLength))
            u >>= PublicSuffixTable.nodesBitsICANN
            u = child(u & mask(PublicSuffixTable.nodesBitsChildren))
            lo = u & mask(PublicSuffixTable.childrenBitsLo)
            u >>= PublicSuffixTable.childrenBitsLo
            hi = u & mask(PublicSuffixTable.childrenBitsHi)
            u >>= PublicSuffixTable.childrenBitsHi + PublicSuffixTable.childrenBitsNodeType
            let wildcard = u & mask(PublicSuffixTable.childrenBitsWildcard) != 0
            if dot == -1 { return wildcard || lo < hi }
            end = dot
        }
    }

    // MARK: the table's encoding (as golang.org/x/net/publicsuffix/list.go)

    private static func decode(_ base64: String) -> [UInt8] {
        guard let data = Data(base64Encoded: base64) else { preconditionFailure("PublicSuffixTable is corrupt") }
        return [UInt8](data)
    }

    private static func mask(_ bits: UInt32) -> UInt32 { (1 << bits) - 1 }

    /// The index of the last '.' in BYTES before END, or -1.
    private static func lastDot(_ bytes: [UInt8], before end: Int) -> Int {
        var i = end - 1
        while i >= 0 { if bytes[i] == 0x2e { return i }; i -= 1 }
        return -1
    }

    /// Node I: 40 bits, big-endian.
    private static func node(_ i: UInt32) -> UInt64 {
        let o = Int(i) * Int(PublicSuffixTable.nodesBits / 8)
        return UInt64(nodes[o]) << 32 | UInt64(nodes[o + 1]) << 24 | UInt64(nodes[o + 2]) << 16
            | UInt64(nodes[o + 3]) << 8 | UInt64(nodes[o + 4])
    }

    /// Children entry I: 32 bits, big-endian.
    private static func child(_ i: UInt32) -> UInt32 {
        let o = Int(i) * 4
        return UInt32(children[o]) << 24 | UInt32(children[o + 1]) << 16 | UInt32(children[o + 2]) << 8
            | UInt32(children[o + 3])
    }

    /// The label of node I, as bytes of `text`.
    private static func nodeLabel(_ i: UInt32) -> ArraySlice<UInt8> {
        var x = node(i)
        let length = Int(x & UInt64(mask(PublicSuffixTable.nodesBitsTextLength)))
        x >>= UInt64(PublicSuffixTable.nodesBitsTextLength)
        let offset = Int(x & UInt64(mask(PublicSuffixTable.nodesBitsTextOffset)))
        return text[offset..<(offset + length)]
    }

    /// The node in [LO, HI) whose label is LABEL (byte order, as Go compares
    /// strings), or `notFound`.
    private static func find(_ label: ArraySlice<UInt8>, _ lo: UInt32, _ hi: UInt32) -> UInt32 {
        var lo = lo, hi = hi
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let s = nodeLabel(mid)
            if s.lexicographicallyPrecedes(label) { lo = mid + 1 }
            else if s.elementsEqual(label) { return mid }
            else { hi = mid }
        }
        return notFound
    }
}
