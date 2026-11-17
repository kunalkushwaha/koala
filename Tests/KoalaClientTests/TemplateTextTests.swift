import Foundation
import Testing
@testable import KoalaClient

/// MAC15 (#492): a skipped template says which way its format differs.
@Test func aTemplateForAnOlderKoalaSaysSoAndThatTheBuiltInIsUsed() {
    let lines = TemplateText.skipped(kind: "policy", name: "openai", version: 1, declared: 1, readable: 2,
                                     builtIn: 2, reason: "template.format: 2")
    #expect(lines == ["  skipped policy openai v1: written for an older koala (format 1; this koala reads 2); built-in v2",
                      "    is used"])
    #expect(lines.allSatisfy { $0.count <= 100 })
}

@Test func aTemplateForANewerKoalaSaysToUpgrade() {
    let lines = TemplateText.skipped(kind: "vm", name: "hermes", version: 3, declared: 2, readable: 1,
                                     builtIn: 1, reason: "/format: The format must be 1.")
    #expect(lines == ["  skipped vm hermes v3: written for a newer koala (format 2; this koala reads 1); upgrade koala to",
                      "    use it"])
    #expect(lines.allSatisfy { $0.count <= 100 })
}

@Test func aNewTemplateForAnOlderKoalaIsNotUsed() {
    #expect(TemplateText.skipped(kind: "policy", name: "x", version: 1, declared: 1, readable: 2, builtIn: nil,
                                 reason: "r").joined().hasSuffix("it isn't used"))
}

@Test func anotherProblemKeepsItsReasonEscaped() {
    let lines = TemplateText.skipped(kind: "policy", name: "evil\u{1b}[31m", version: 2, declared: 2, readable: 2,
                                     builtIn: 2, reason: "groups: bad\u{1b}[2J")
    let text = lines.joined()
    #expect(text.contains("this koala can't read it ("))
    #expect(!text.contains("\u{1b}"))
}

@Test func theDeclaredFormatIsAWholeNumberOrNothing() {
    #expect(TemplateText.declaredFormat(Data(#"{"format":1,"name":"a"}"#.utf8)) == 1)
    #expect(TemplateText.declaredFormat(Data(#"{"format":true}"#.utf8)) == nil)
    #expect(TemplateText.declaredFormat(Data(#"{"format":"2"}"#.utf8)) == nil)
    #expect(TemplateText.declaredFormat(Data(#"[1]"#.utf8)) == nil)
    #expect(TemplateText.declaredFormat(Data("not json".utf8)) == nil)
    #expect(TemplateText.declaredFormat(nil) == nil)
}
