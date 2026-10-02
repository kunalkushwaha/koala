import Foundation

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
        var parser = DuplicateKeyParser(bytes: Array(data))
        try parser.parseDocument()
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw StrictJSONError.invalid
        }
        guard let object = value as? [String: Any] else { throw StrictJSONError.objectRequired }
        if let allowedTopLevelKeys,
           let unknown = object.keys.filter({ !allowedTopLevelKeys.contains($0) }).sorted().first {
            throw StrictJSONError.unknownField(unknown)
        }
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

private struct DuplicateKeyParser {
    let bytes: [UInt8]
    var index = 0

    mutating func parseDocument() throws {
        skipWhitespace()
        try parseValue()
        skipWhitespace()
        guard index == bytes.count else { throw StrictJSONError.invalid }
    }

    private mutating func parseValue() throws {
        skipWhitespace()
        guard let byte = current else { throw StrictJSONError.invalid }
        switch byte {
        case 0x7b: try parseObject()
        case 0x5b: try parseArray()
        case 0x22: _ = try parseString()
        case 0x74: try consume("true")
        case 0x66: try consume("false")
        case 0x6e: try consume("null")
        case 0x2d, 0x30...0x39: try parseNumber()
        default: throw StrictJSONError.invalid
        }
    }

    private mutating func parseObject() throws {
        index += 1
        skipWhitespace()
        if current == 0x7d { index += 1; return }
        var keys = Set<String>()
        while true {
            guard current == 0x22 else { throw StrictJSONError.invalid }
            let key = try parseString()
            guard keys.insert(key).inserted else { throw StrictJSONError.duplicateKey(key) }
            skipWhitespace()
            guard current == 0x3a else { throw StrictJSONError.invalid }
            index += 1
            try parseValue()
            skipWhitespace()
            if current == 0x7d { index += 1; return }
            guard current == 0x2c else { throw StrictJSONError.invalid }
            index += 1
            skipWhitespace()
        }
    }

    private mutating func parseArray() throws {
        index += 1
        skipWhitespace()
        if current == 0x5d { index += 1; return }
        while true {
            try parseValue()
            skipWhitespace()
            if current == 0x5d { index += 1; return }
            guard current == 0x2c else { throw StrictJSONError.invalid }
            index += 1
        }
    }

    private mutating func parseString() throws -> String {
        let start = index
        guard current == 0x22 else { throw StrictJSONError.invalid }
        index += 1
        while let byte = current {
            if byte == 0x22 {
                index += 1
                let slice = Data(bytes[start..<index])
                guard let string = try? JSONSerialization.jsonObject(
                    with: Data([0x5b]) + slice + Data([0x5d])) as? [String],
                      let value = string.first else { throw StrictJSONError.invalid }
                return value
            }
            if byte < 0x20 { throw StrictJSONError.invalid }
            if byte == 0x5c {
                index += 1
                guard let escape = current else { throw StrictJSONError.invalid }
                if escape == 0x75 {
                    index += 1
                    for _ in 0..<4 {
                        guard let hex = current,
                              (0x30...0x39).contains(hex) || (0x41...0x46).contains(hex)
                                || (0x61...0x66).contains(hex) else {
                            throw StrictJSONError.invalid
                        }
                        index += 1
                    }
                    continue
                }
                guard [0x22, 0x5c, 0x2f, 0x62, 0x66, 0x6e, 0x72, 0x74].contains(escape)
                else { throw StrictJSONError.invalid }
            }
            index += 1
        }
        throw StrictJSONError.invalid
    }

    private mutating func parseNumber() throws {
        if current == 0x2d { index += 1 }
        guard let byte = current else { throw StrictJSONError.invalid }
        if byte == 0x30 {
            index += 1
            if let next = current, (0x30...0x39).contains(next) { throw StrictJSONError.invalid }
        } else {
            guard (0x31...0x39).contains(byte) else { throw StrictJSONError.invalid }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
        if current == 0x2e {
            index += 1
            guard let digit = current, (0x30...0x39).contains(digit) else {
                throw StrictJSONError.invalid
            }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
        if current == 0x65 || current == 0x45 {
            index += 1
            if current == 0x2b || current == 0x2d { index += 1 }
            guard let digit = current, (0x30...0x39).contains(digit) else {
                throw StrictJSONError.invalid
            }
            while let next = current, (0x30...0x39).contains(next) { index += 1 }
        }
    }

    private mutating func consume(_ literal: String) throws {
        let value = Array(literal.utf8)
        guard index + value.count <= bytes.count,
              Array(bytes[index..<(index + value.count)]) == value else {
            throw StrictJSONError.invalid
        }
        index += value.count
    }

    private mutating func skipWhitespace() {
        while let byte = current, [0x20, 0x09, 0x0a, 0x0d].contains(byte) { index += 1 }
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }
}
