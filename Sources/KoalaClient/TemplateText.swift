import Foundation

/// `koala template update`'s line for a template it skipped (#492): which way
/// its format differs from the one this koala reads, so the user knows whether
/// an older tap or an older koala is behind.
public enum TemplateText {
    /// - declared: the file's `format`, if it has a whole number there.
    /// - readable: the one format this koala reads for that kind.
    /// - builtIn: this koala's built-in version of that template, if any.
    public static func skipped(kind: String, name: String, version: Int, declared: Int?, readable: Int,
                               builtIn: Int?, reason: String) -> [String] {
        let head = "  skipped \(TerminalText.escape(kind)) \(TerminalText.escape(name)) v\(version): "
        let text: String
        let fallback = builtIn.map { "built-in v\($0) is used" } ?? "it isn't used"
        switch declared {
        case let format? where format < readable:
            text = head + "written for an older koala (format \(format); this koala reads \(readable)); " + fallback
        case let format? where format > readable:
            text = head + "written for a newer koala (format \(format); this koala reads \(readable)); "
                + "upgrade koala to use it"
        default:
            text = head + "this koala can't read it (\(TerminalText.escape(reason)))"
        }
        return CLIHelp.wrapLine(text, indent: 4)
    }

    /// The `format` a template file declares: a JSON object's whole-number
    /// `format`; nil for anything else.
    public static func declaredFormat(_ data: Data?) -> Int? {
        struct Head: Decodable { let format: Int }
        guard let data else { return nil }
        return try? JSONDecoder().decode(Head.self, from: data).format
    }
}
