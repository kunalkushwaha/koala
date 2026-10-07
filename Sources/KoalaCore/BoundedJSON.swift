import Foundation

public enum BoundedJSONError: Error, Equatable, Sendable {
    case tooDeep(Int)
}

/// S02A2 (F2): Foundation's `JSONSerialization` recurses once per nesting
/// level, and about 4,000 levels (20 KB) crashed the process. Untrusted JSON
/// read with it goes through `object` instead, which first measures the
/// nesting without recursion.
public enum BoundedJSON {
    public static let defaultMaximumDepth = 64

    /// The JSON value of `data`, after refusing more than `maximumDepth`
    /// nested arrays and objects. Everything else is left to
    /// `JSONSerialization`, which still rejects malformed input.
    public static func object(_ data: Data, maximumDepth: Int = defaultMaximumDepth) throws -> Any {
        let depth = nesting(data, stopAbove: maximumDepth)
        guard depth <= maximumDepth else { throw BoundedJSONError.tooDeep(maximumDepth) }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// The deepest nesting of `[` and `{` outside strings, stopping once it
    /// passes `limit`. Unbalanced input is measured as far as it goes.
    static func nesting(_ data: Data, stopAbove limit: Int) -> Int {
        var depth = 0, deepest = 0
        var inString = false, escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }  // backslash
                else if byte == 0x22 { inString = false }  // quote
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x5B, 0x7B:  // [ {
                depth += 1
                if depth > deepest {
                    deepest = depth
                    if deepest > limit { return deepest }
                }
            case 0x5D, 0x7D: depth = max(0, depth - 1)  // ] }
            default: break
            }
        }
        return deepest
    }
}
