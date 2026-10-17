import Darwin
import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore

// S04A1: fault points for crash qualification. Only `-D KOALA_FAULT_POINTS`
// builds crash; these tests run in a normal build, where `hit` is empty.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func scratch() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("s04a1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func aNormalBuildHasNoFaultPoints() {
    #expect(!FaultPoints.compiledIn)
    // Nothing reads the fault file: hitting a point returns.
    FaultPoints.hit("start.admitted")
    FaultPoints.hit("store.afterCreateCommit")
}

@Test func theFaultFileNamesOnePointAndAnAbsoluteMarker() {
    #expect(FaultPoints.parse(Data(#"{"point":"start.launched","marker":"/tmp/m"}"#.utf8))! == ("start.launched", "/tmp/m"))
    for bad in [#""#, #"{}"#, #"{"point":"","marker":"/tmp/m"}"#, #"{"point":"x","marker":"relative/m"}"#,
                #"{"point":"x"}"#, #"["x"]"#, "not json"] {
        #expect(FaultPoints.parse(Data(bad.utf8)) == nil, "\(bad)")
    }
}

@Test func theMarkerMakesACrashOneShot() throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent("marker").path
    #expect(FaultPoints.claim(marker: marker, point: "stop.begun"))
    #expect(!FaultPoints.claim(marker: marker, point: "stop.begun"), "the relaunched process passes the point")
    let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: marker))) as? [String: Any])
    #expect(record["point"] as? String == "stop.begun" && record["pid"] as? Int == Int(getpid()))
    var status = stat()
    #expect(stat(marker, &status) == 0 && status.st_mode & 0o777 == 0o600)
    // A link where the marker goes is never followed.
    let link = directory.appendingPathComponent("link").path
    let target = directory.appendingPathComponent("target").path
    #expect(symlink(target, link) == 0)
    #expect(!FaultPoints.claim(marker: link, point: "stop.begun") && !FileManager.default.fileExists(atPath: target))
}

/// Every point in `Sources/` is in the harness's manifest, and every manifest
/// point is in `Sources/` (a store point is a `StoreFaultPoint`).
@Test func theHarnessManifestMatchesTheSources() throws {
    let manifest = try #require(try JSONSerialization.jsonObject(
        with: Data(contentsOf: root.appendingPathComponent("scripts/fixtures/s04a1-points.json"))) as? [String: Any])
    let points = Set(try #require(manifest["cases"] as? [[String: Any]]).compactMap { $0["point"] as? String })
    #expect(points.count == 20)
    var named: Set<String> = []
    let walker = try #require(FileManager.default.enumerator(atPath: root.appendingPathComponent("Sources").path))
    let pattern = try NSRegularExpression(pattern: #"FaultPoints\.hit\("([a-z][a-z.-]+)"\)"#)
    while let relative = walker.nextObject() as? String {
        guard relative.hasSuffix(".swift") else { continue }
        let text = try String(contentsOf: root.appendingPathComponent("Sources").appendingPathComponent(relative), encoding: .utf8)
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            named.insert(String(text[Range(match.range(at: 1), in: text)!]))
        }
    }
    #expect(named == points.filter { !$0.hasPrefix("store.") }, "\(named.symmetricDifference(points.filter { !$0.hasPrefix("store.") }))")
    for point in points where point.hasPrefix("store.") {
        #expect(StoreFaultPoint(rawValue: String(point.dropFirst(6))) != nil, "\(point)")
    }
}
