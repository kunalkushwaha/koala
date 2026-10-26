import KoalaSystem
import Foundation

/// W11: `koala edit VM`. The exported document goes to a private file, the
/// user's editor changes it, and the result is judged before anything is
/// sent. The file is kept whenever the edit is not applied, so no work is
/// lost.
public enum SpecEditor {
    public enum Outcome: Equatable {
        case unchanged
        /// The edited spec (the document's `spec`), validated.
        case changed(spec: Data)
        case invalid(reason: String)
    }

    /// The document `koala inspect --export` prints, pretty-printed.
    public static func document(spec: Any) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: ["apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": spec] as [String: Any],
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        return data
    }

    /// Writes `document` to `NAME.json` (mode 0600) in a new mode-0700
    /// directory under the temporary directory; returns its path.
    public static func write(_ document: Data, name: String, temporary: String = NSTemporaryDirectory()) throws -> String {
        var template = Array((temporary.hasSuffix("/") ? temporary : temporary + "/").utf8CString.dropLast())
            + Array("koala-edit.XXXXXX".utf8CString)
        guard let directory = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }).map({ String(cString: $0) })
        else { throw CLIUsageError.invalid("cannot create a private directory for the edit") }
        let safe = name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
        let path = directory + "/" + (safe && !name.isEmpty ? name : "vm") + ".json"
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CLIUsageError.invalid("cannot create \(path)") }
        defer { close(descriptor) }
        let written = document.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress, $0.count) }
        guard written == document.count else { throw CLIUsageError.invalid("cannot write \(path)") }
        return path
    }

    /// `$VISUAL`, else `$EDITOR`, else `vi`, run by `/bin/sh` so an editor
    /// with arguments (`code --wait`) works; the path is passed as `$1`.
    public static func editorCommand(environment: [String: String]) -> [String] {
        let editor = [environment["VISUAL"], environment["EDITOR"]].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "vi"
        return ["/bin/sh", "-c", editor + " \"$1\"", "sh"]
    }

    /// Judges the edited file against the original document. `canonicalSpec`
    /// validates a whole document and returns its spec in canonical form (the
    /// CLI passes `ConfigurationParser`'s), so a change of layout alone is no
    /// change.
    public static func evaluate(original: Data, path: String, canonicalSpec: (Data) throws -> Data) -> Outcome {
        guard let edited = FileManager.default.contents(atPath: path) else { return .invalid(reason: "the file is gone") }
        if edited == original { return .unchanged }
        do {
            let spec = try canonicalSpec(edited)
            if let previous = try? canonicalSpec(original), previous == spec { return .unchanged }
            return .changed(spec: spec)
        } catch {
            return .invalid(reason: "\(error)")
        }
    }

    /// Removes the file and its private directory.
    public static func remove(_ path: String) {
        unlink(path)
        rmdir((path as NSString).deletingLastPathComponent)
    }
}
