import KoalaSystem
import Foundation
import KoalaCore
import Testing

private func canonicalRoot() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w05b2-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(base.path, &buffer) != nil else { throw POSIXError(.ENOENT) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

private func write(_ url: URL, bytes: Int) throws {
    try Data(repeating: 0x5a, count: bytes).write(to: url)
}

@Test func allocationNeverFollowsGuestLinksOrLeavesTheShare() throws {
    let root = try canonicalRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let share = root.appendingPathComponent("output", isDirectory: true)
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try write(outside.appendingPathComponent("large.bin"), bytes: 8 << 20)
    try write(share.appendingPathComponent("small.bin"), bytes: 64 << 10)
    let nested = share.appendingPathComponent("nested/deeper", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try write(nested.appendingPathComponent("inner.bin"), bytes: 32 << 10)
    // Guest-planted links: to a large file outside, to an outside directory,
    // a relative escape, and a loop.
    let fm = FileManager.default
    try fm.createSymbolicLink(atPath: share.appendingPathComponent("abs-file").path,
                              withDestinationPath: outside.appendingPathComponent("large.bin").path)
    try fm.createSymbolicLink(atPath: share.appendingPathComponent("abs-dir").path,
                              withDestinationPath: outside.path)
    try fm.createSymbolicLink(atPath: share.appendingPathComponent("rel-escape").path,
                              withDestinationPath: "../outside/large.bin")
    try fm.createSymbolicLink(atPath: nested.appendingPathComponent("loop").path,
                              withDestinationPath: share.path)

    let grant = try #require(try ShareGrantAuthorizer.authorize(
        [ShareGrantRequest(source: share.path, destination: "/out", readOnly: false)],
        koalaRoots: [], at: "t").first)
    let allocation = try ShareAllocationScanner.scan(grant)
    #expect(allocation.regularFiles == 2 && allocation.symbolicLinks == 4)
    #expect(allocation.directories == 3 && !allocation.truncated)
    #expect(allocation.allocatedBytes >= 96 << 10)
    #expect(allocation.allocatedBytes < 8 << 20, "outside file was never counted")

    let view = ShareInspectionView.inspect(grant)
    #expect(view.allocation == allocation && !view.countsTowardDiskLimit)
    #expect(view.grant.hostTrust == "untrusted-output")
}

@Test func allocationRefusesAReplacedRootAndBoundsTheWalk() throws {
    let root = try canonicalRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let share = root.appendingPathComponent("output", isDirectory: true)
    try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    for index in 0..<20 { try write(share.appendingPathComponent("f\(index)"), bytes: 1) }
    let grant = try #require(try ShareGrantAuthorizer.authorize(
        [ShareGrantRequest(source: share.path, destination: "/out", readOnly: false)],
        koalaRoots: [], at: "t").first)
    #expect(try ShareAllocationScanner.scan(grant, maximumEntries: 5).truncated)

    try FileManager.default.moveItem(at: share, to: root.appendingPathComponent("away"))
    try FileManager.default.createSymbolicLink(
        at: share, withDestinationURL: root.appendingPathComponent("away"))
    #expect(throws: ShareAllocationError.self) { _ = try ShareAllocationScanner.scan(grant) }
    #expect(ShareInspectionView.inspect(grant).allocationError == "SHARE_UNAVAILABLE")
}
