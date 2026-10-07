import Foundation

public enum JSONNode: Codable, Equatable, Sendable {
    case object([String: JSONNode])
    case array([JSONNode])
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let item = try? value.decode(Bool.self) { self = .bool(item) }
        else if let item = try? value.decode(Int64.self) { self = .integer(item) }
        else if let item = try? value.decode(Double.self), item.isFinite { self = .number(item) }
        else if let item = try? value.decode(String.self) { self = .string(item) }
        else if let item = try? value.decode([JSONNode].self) { self = .array(item) }
        else { self = .object(try value.decode([String: JSONNode].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let item): try value.encode(item)
        case .array(let item): try value.encode(item)
        case .string(let item): try value.encode(item)
        case .integer(let item): try value.encode(item)
        case .number(let item): try value.encode(item)
        case .bool(let item): try value.encode(item)
        case .null: try value.encodeNil()
        }
    }
}

public enum StrictJSONDocumentError: Error, Equatable, Sendable {
    case tooLarge(limit: Int)
    case invalidUTF8
    case invalid(pointer: String)
    case duplicateKey(pointer: String)
}

public struct StrictJSONDocument: Equatable, Sendable {
    public static let defaultMaximumBytes = 1_048_576
    /// S02A2 (F3): 128 left too little stack for the recursive parser: S02A1
    /// crashed it at about 130 levels under ASan.
    public static let defaultMaximumDepth = 64

    public let root: JSONNode
    public let canonicalData: Data

    public static func parse(
        _ data: Data,
        maximumBytes: Int = defaultMaximumBytes,
        maximumDepth: Int = defaultMaximumDepth
    ) throws -> StrictJSONDocument {
        guard data.count <= maximumBytes else {
            throw StrictJSONDocumentError.tooLarge(limit: maximumBytes)
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw StrictJSONDocumentError.invalidUTF8
        }
        var parser = Parser(bytes: Array(data), maximumDepth: maximumDepth)
        let root = try parser.parseDocument()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return StrictJSONDocument(root: root, canonicalData: try encoder.encode(root))
    }
}

private struct Parser {
    let bytes: [UInt8]
    let maximumDepth: Int
    var index = 0

    mutating func parseDocument() throws -> JSONNode {
        skipWhitespace()
        let value = try parseValue(path: [], depth: 0)
        skipWhitespace()
        guard index == bytes.count else { throw invalid([]) }
        return value
    }

    private mutating func parseValue(path: [String], depth: Int) throws -> JSONNode {
        guard depth <= maximumDepth else { throw invalid(path) }
        skipWhitespace()
        guard let byte = current else { throw invalid(path) }
        switch byte {
        case 0x7b: return try parseObject(path: path, depth: depth)
        case 0x5b: return try parseArray(path: path, depth: depth)
        case 0x22: return .string(try parseString(path))
        case 0x74:
            try consume("true", path: path)
            return .bool(true)
        case 0x66:
            try consume("false", path: path)
            return .bool(false)
        case 0x6e:
            try consume("null", path: path)
            return .null
        case 0x2d, 0x30...0x39: return try parseNumber(path)
        default: throw invalid(path)
        }
    }

    private mutating func parseObject(path: [String], depth: Int) throws -> JSONNode {
        index += 1
        skipWhitespace()
        if current == 0x7d {
            index += 1
            return .object([:])
        }
        var result: [String: JSONNode] = [:]
        while true {
            guard current == 0x22 else { throw invalid(path) }
            let key = try parseString(path)
            let childPath = path + [key]
            guard result[key] == nil else {
                throw StrictJSONDocumentError.duplicateKey(pointer: pointer(childPath))
            }
            skipWhitespace()
            guard current == 0x3a else { throw invalid(childPath) }
            index += 1
            result[key] = try parseValue(path: childPath, depth: depth + 1)
            skipWhitespace()
            if current == 0x7d {
                index += 1
                return .object(result)
            }
            guard current == 0x2c else { throw invalid(path) }
            index += 1
            skipWhitespace()
        }
    }

    private mutating func parseArray(path: [String], depth: Int) throws -> JSONNode {
        index += 1
        skipWhitespace()
        if current == 0x5d {
            index += 1
            return .array([])
        }
        var result: [JSONNode] = []
        while true {
            result.append(try parseValue(
                path: path + [String(result.count)], depth: depth + 1))
            skipWhitespace()
            if current == 0x5d {
                index += 1
                return .array(result)
            }
            guard current == 0x2c else { throw invalid(path) }
            index += 1
            skipWhitespace()
        }
    }

    private mutating func parseString(_ path: [String]) throws -> String {
        let start = index
        guard current == 0x22 else { throw invalid(path) }
        index += 1
        while let byte = current {
            if byte == 0x22 {
                index += 1
                let data = Data(bytes[start..<index])
                guard let value = try? JSONDecoder().decode(String.self, from: data) else {
                    throw invalid(path)
                }
                return value
            }
            if byte < 0x20 { throw invalid(path) }
            if byte == 0x5c {
                index += 1
                guard let escape = current else { throw invalid(path) }
                if escape == 0x75 {
                    index += 1
                    for _ in 0..<4 {
                        guard let hex = current,
                              (0x30...0x39).contains(hex) || (0x41...0x46).contains(hex)
                                || (0x61...0x66).contains(hex) else {
                            throw invalid(path)
                        }
                        index += 1
                    }
                    continue
                }
                guard [0x22, 0x5c, 0x2f, 0x62, 0x66, 0x6e, 0x72, 0x74].contains(escape)
                else { throw invalid(path) }
            }
            index += 1
        }
        throw invalid(path)
    }

    private mutating func parseNumber(_ path: [String]) throws -> JSONNode {
        let start = index
        if current == 0x2d { index += 1 }
        guard let byte = current else { throw invalid(path) }
        if byte == 0x30 {
            index += 1
            if let next = current, (0x30...0x39).contains(next) { throw invalid(path) }
        } else {
            guard (0x31...0x39).contains(byte) else { throw invalid(path) }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
        var integral = true
        if current == 0x2e {
            integral = false
            index += 1
            guard let digit = current, (0x30...0x39).contains(digit) else {
                throw invalid(path)
            }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
        if current == 0x65 || current == 0x45 {
            integral = false
            index += 1
            if current == 0x2b || current == 0x2d { index += 1 }
            guard let digit = current, (0x30...0x39).contains(digit) else {
                throw invalid(path)
            }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if integral, let value = Int64(text) { return .integer(value) }
        guard let value = Double(text), value.isFinite else { throw invalid(path) }
        return .number(value)
    }

    private mutating func consume(_ literal: String, path: [String]) throws {
        let expected = Array(literal.utf8)
        guard index + expected.count <= bytes.count,
              Array(bytes[index..<(index + expected.count)]) == expected else {
            throw invalid(path)
        }
        index += expected.count
    }

    private mutating func skipWhitespace() {
        while let byte = current, [0x20, 0x09, 0x0a, 0x0d].contains(byte) { index += 1 }
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    private func invalid(_ path: [String]) -> StrictJSONDocumentError {
        .invalid(pointer: pointer(path))
    }

    private func pointer(_ path: [String]) -> String {
        guard !path.isEmpty else { return "" }
        return "/" + path.map {
            $0.replacingOccurrences(of: "~", with: "~0")
                .replacingOccurrences(of: "/", with: "~1")
        }.joined(separator: "/")
    }
}
