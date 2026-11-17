import Foundation
import Testing
@testable import KoalaSystem
#if canImport(Darwin)
import Darwin
#endif

/// MAC16 (#507): chunked reads give every byte once, and don't keep chunks.
@Test func forEachGivesEveryByteOnceInOrder() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac16-\(UUID().uuidString)")
    let bytes = Data((0..<100_003).map { UInt8($0 % 251) })
    try bytes.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
    var seen = Data(), sizes: [Int] = []
    let total = try FileChunks.forEach(handle, size: 4096) { seen.append($0); sizes.append($0.count) }
    #expect(seen == bytes)
    #expect(total == 100_003)
    #expect(sizes.dropLast().allSatisfy { $0 == 4096 } && sizes.last == 100_003 % 4096)
}

@Test func anEmptyFileGivesNoChunk() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac16-\(UUID().uuidString)")
    try Data().write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
    var calls = 0
    #expect(try FileChunks.forEach(handle, size: 4096) { _ in calls += 1 } == 0)
    #expect(calls == 0)
    #expect(try FileChunks.next(handle, size: 4096).isEmpty)
}

@Test func nextReadsTheFileInChunks() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac16-\(UUID().uuidString)")
    let bytes = Data((0..<10_000).map { UInt8($0 & 0xff) })
    try bytes.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
    var seen = Data()
    while true { let chunk = try FileChunks.next(handle, size: 3000); if chunk.isEmpty { break }; seen.append(chunk) }
    #expect(seen == bytes)
}

@Test func anErrorFromTheBodyStopsTheReading() throws {
    struct Stop: Error {}
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac16-\(UUID().uuidString)")
    try Data(count: 50_000).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
    var calls = 0
    #expect(throws: Stop.self) { try FileChunks.forEach(handle, size: 1000) { _ in calls += 1; if calls == 3 { throw Stop() } } }
    #expect(calls == 3)
}

#if canImport(Darwin)
/// The regression itself: a 512 MiB file read on a Swift concurrency thread,
/// as the manager hashes a prepared root disk. Before MAC16 the footprint grew
/// by the file's size (2 GiB file: 2059 MB); now by at most a few chunks.
@Test func readingABigFileInATaskDoesNotKeepItInMemory() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac16-\(UUID().uuidString)")
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try FileHandle(forWritingTo: url)
    try writer.truncate(atOffset: 512 << 20); try writer.close()   // sparse: reads give zeros, fast
    let growth = try await Task.detached { () -> Int64 in
        let before = footprint()
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var peak: Int64 = 0
        let total = try FileChunks.forEach(handle, size: 1 << 20) { _ in peak = max(peak, footprint() - before) }
        #expect(total == 512 << 20)
        return peak
    }.value
    #expect(growth < 64 << 20, "the footprint grew \(growth >> 20) MiB while reading 512 MiB")
}

private func footprint() -> Int64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
}
#endif
