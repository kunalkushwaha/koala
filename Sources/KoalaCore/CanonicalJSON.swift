import Foundation

enum CanonicalJSON {
    static func objectString(_ data: Data) throws -> String {
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw StateStoreError.invalidInput("JSON is invalid")
        }
        guard value is [String: Any] else {
            throw StateStoreError.invalidInput("JSON root must be an object")
        }
        let encoded = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: encoded, as: UTF8.self)
    }
}
