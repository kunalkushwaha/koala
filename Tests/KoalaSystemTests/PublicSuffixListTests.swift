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
    #expect(table.contains("const numTLD = \(PublicSuffixTable.numTLD)"))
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
