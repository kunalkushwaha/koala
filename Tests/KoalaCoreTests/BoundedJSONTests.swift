import Foundation
@testable import KoalaCore
import Testing

private func nested(_ depth: Int, array: Bool) -> Data {
    let open = array ? "[" : "{\"a\":", close = array ? "]" : "}"
    return Data((String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)).utf8)
}

/// S02A2 (F2): nesting is measured without recursion before JSONSerialization.
@Test func boundedJSONRefusesDeepNestingBeforeParsing() throws {
    for array in [true, false] {
        #expect(throws: Never.self) { _ = try BoundedJSON.object(nested(64, array: array)) }
        #expect(throws: BoundedJSONError.tooDeep(64)) { _ = try BoundedJSON.object(nested(65, array: array)) }
        // The input that crashed the process (about 4,000 levels) is refused, not parsed.
        #expect(throws: BoundedJSONError.tooDeep(64)) { _ = try BoundedJSON.object(nested(4_096, array: array)) }
    }
    #expect(throws: BoundedJSONError.tooDeep(2)) { _ = try BoundedJSON.object(Data("[[[1]]]".utf8), maximumDepth: 2) }
}

@Test func boundedJSONIgnoresBracketsInsideStrings() throws {
    let brackets = String(repeating: "[", count: 200)
    let value = try BoundedJSON.object(Data("{\"a\":\"\(brackets)\",\"b\":\"\\\"[[[\\\\\"}".utf8)) as? [String: String]
    #expect(value?["a"] == brackets)
    #expect(value?["b"] == "\"[[[\\")
    #expect(BoundedJSON.nesting(Data("\"[[[[\" [ \"]]\" ]".utf8), stopAbove: 64) == 1)
}

@Test func boundedJSONLeavesMalformedInputToTheParser() {
    for text in ["[1,", "{\"a\":}", "]]]][", "\"unterminated", ""] {
        #expect(throws: (any Error).self, "\(text)") { _ = try BoundedJSON.object(Data(text.utf8)) }
    }
    #expect(BoundedJSON.nesting(Data("]]]][".utf8), stopAbove: 64) == 1)
}

/// S02A2 (F3): the strict parser's default depth is 64.
@Test func strictDocumentDefaultDepthIsSixtyFour() throws {
    #expect(StrictJSONDocument.defaultMaximumDepth == 64)
    _ = try StrictJSONDocument.parse(nested(64, array: true))
    #expect(throws: (any Error).self) { _ = try StrictJSONDocument.parse(nested(4_096, array: true)) }
}
