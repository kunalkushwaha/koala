import Foundation

enum CanonicalJSON {
    static func objectString(_ data: Data) throws -> String {
        let document: StrictJSONDocument
        do {
            document = try StrictJSONDocument.parse(data)
        } catch {
            throw StateStoreError.invalidInput("JSON is invalid")
        }
        guard case .object = document.root else {
            throw StateStoreError.invalidInput("JSON root must be an object")
        }
        return String(decoding: document.canonicalData, as: UTF8.self)
    }
}
