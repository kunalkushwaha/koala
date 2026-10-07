import Foundation
import KoalaCore

public enum StrictJSONError: Error, Equatable, Sendable {
    case invalid
    case duplicateKey(String)
    case unknownField(String)
    case objectRequired
}

public enum StrictJSON {
    public static func canonicalObject(
        _ data: Data, allowedTopLevelKeys: Set<String>? = nil
    ) throws -> Data {
        let document: StrictJSONDocument
        do {
            // S02A2 (F1): bounded depth; callers bound the bytes (1 MiB API
            // bodies and worker frames, 4 MiB manifests).
            document = try StrictJSONDocument.parse(
                data, maximumBytes: Int.max, maximumDepth: StrictJSONDocument.defaultMaximumDepth)
        } catch StrictJSONDocumentError.duplicateKey(let pointer) {
            throw StrictJSONError.duplicateKey(pointerComponent(pointer))
        } catch {
            throw StrictJSONError.invalid
        }
        guard case .object(let object) = document.root else {
            throw StrictJSONError.objectRequired
        }
        if let allowedTopLevelKeys,
           let unknown = object.keys.filter({ !allowedTopLevelKeys.contains($0) }).sorted().first {
            throw StrictJSONError.unknownField(unknown)
        }
        return document.canonicalData
    }

    private static func pointerComponent(_ pointer: String) -> String {
        guard let component = pointer.split(separator: "/").last else { return "" }
        return component.replacingOccurrences(of: "~1", with: "/")
            .replacingOccurrences(of: "~0", with: "~")
    }
}
