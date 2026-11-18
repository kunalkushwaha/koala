import Foundation
import Testing
@testable import KoalaSystem

// W19B F1: the Swift public suffix list is koala-net's, byte for byte, and
// answers as koala-net does, so `koala create` refuses what the helper would.

private let helperCopy = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("NetworkHelper/internal/publicsuffix")

@Test func theEmbeddedTableIsKoalaNetsCopyByteForByte() throws {
    for (name, bytes) in PublicSuffixList.dataFiles {
        let go = try Data(contentsOf: helperCopy.appendingPathComponent("data/\(name)"))
        #expect([UInt8](go) == bytes, "data/\(name): regenerate with scripts/generate-publicsuffix-swift.py --write")
    }
    let table = try String(contentsOf: helperCopy.appendingPathComponent("table.go"), encoding: .utf8)
    #expect(table.contains("const version = \"\(PublicSuffixTable.version)\""))
}

// #485 N2: every integer constant of table.go, the bit widths included, is
// the Swift table's, and there is none the Swift reader doesn't know. An
// x/net update that changes the layout fails here.
@Test func everyTableConstantIsKoalaNets() throws {
    let swift: [String: UInt32] = [
        "nodesBits": PublicSuffixTable.nodesBits,
        "nodesBitsChildren": PublicSuffixTable.nodesBitsChildren,
        "nodesBitsICANN": PublicSuffixTable.nodesBitsICANN,
        "nodesBitsTextOffset": PublicSuffixTable.nodesBitsTextOffset,
        "nodesBitsTextLength": PublicSuffixTable.nodesBitsTextLength,
        "childrenBitsWildcard": PublicSuffixTable.childrenBitsWildcard,
        "childrenBitsNodeType": PublicSuffixTable.childrenBitsNodeType,
        "childrenBitsHi": PublicSuffixTable.childrenBitsHi,
        "childrenBitsLo": PublicSuffixTable.childrenBitsLo,
        "nodeTypeNormal": PublicSuffixTable.nodeTypeNormal,
        "nodeTypeException": PublicSuffixTable.nodeTypeException,
        "nodeTypeParentOnly": PublicSuffixTable.nodeTypeParentOnly,
        "numTLD": PublicSuffixTable.numTLD,
    ]
    let table = try String(contentsOf: helperCopy.appendingPathComponent("table.go"), encoding: .utf8)
    #expect(goConstants(table) == swift, "regenerate with scripts/generate-publicsuffix-swift.py --write")
}

@Test func theConstantReaderSeesANewOrChangedConstant() {
    let table = """
        const (
        \tnodesBits           = 40
        \tnodesBitsChildren = 11
        )
        const numTLD = 1450
        var text string
        """
    #expect(goConstants(table) == ["nodesBits": 40, "nodesBitsChildren": 11, "numTLD": 1450])
}

/// Go's `name = 123` lines, in or out of a `const (...)` block.
private func goConstants(_ table: String) -> [String: UInt32] {
    var result: [String: UInt32] = [:]
    for line in table.split(separator: "\n") {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("const ") { text = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty, parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
              let value = UInt32(parts[1]) else { continue }
        result[parts[0]] = value
    }
    return result
}

private struct Agreement: Decodable { let name: String; let suffix: String; let hasRuleBelow: Bool }

@Test func theSwiftAndGoListsAgreeOnTheSharedFixture() throws {
    let data = try Data(contentsOf: helperCopy.appendingPathComponent("testdata/agreement.json"))
    let entries = try JSONDecoder().decode([Agreement].self, from: data)
    #expect(entries.count >= 1500)
    var mismatches: [String] = []
    for entry in entries {
        let suffix = PublicSuffixList.publicSuffix(entry.name), below = PublicSuffixList.hasRuleBelow(entry.name)
        if suffix != entry.suffix || below != entry.hasRuleBelow {
            mismatches.append("\(entry.name): \(suffix) \(below), Go says \(entry.suffix) \(entry.hasRuleBelow)")
        }
    }
    #expect(mismatches.isEmpty, "\(mismatches.prefix(5))")
}

// The same grants koala-net's TestDomainGrantsRefusePublicSuffixes uses.
@Test func publicSuffixGrantsAreRefusedAsKoalaNetRefusesThem() {
    let refused: [(String, String)] = [
        ("*.co.uk", "is a public suffix"), ("co.uk", "is a public suffix"),
        ("*.github.io", "is a public suffix"), ("github.io", "is a public suffix"),
        ("*.githubusercontent.com", "is a public suffix"),
        ("*.xn--55qx5d.cn", "is a public suffix"), ("xn--55qx5d.cn", "is a public suffix"),
        ("*.amazonaws.com", "covers a public suffix"),
    ]
    for (grant, why) in refused {
        #expect(DomainName.publicSuffixProblem(grant) == why, "\(grant)")
    }
    for grant in ["*.pypi.org", "pypi.org", "files.pythonhosted.org", "raw.githubusercontent.com",
                  "user.github.io", "*.user.github.io", "s3.amazonaws.com.example.com",
                  "bucket.s3.amazonaws.com", "*.example.xn--fiqs8s", "example.xn--55qx5d.cn", "*.example.co.uk"] {
        #expect(DomainName.publicSuffixProblem(grant) == nil, "\(grant)")
    }
}
