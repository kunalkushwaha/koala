import Foundation

/// MAC16 (#507): reads a file in chunks without keeping them.
///
/// On Darwin, each `FileHandle.read(upToCount:)` returns data that is
/// autoreleased, and a Swift concurrency thread doesn't drain its pool until
/// the task ends. A plain loop therefore held the whole file in memory: hashing
/// a VM's prepared root disk took the manager to several GB. Each chunk here is
/// read and handed to `body` inside its own pool, so at most one chunk is live.
/// Linux has no autorelease pool; the loop is the same there.
public enum FileChunks {
    /// Calls `body` with each chunk of `handle`, from its current offset to the
    /// end, `size` bytes at most each. Returns the bytes read.
    @discardableResult
    public static func forEach(_ handle: FileHandle, size: Int, _ body: (Data) throws -> Void) throws -> Int64 {
        precondition(size > 0)
        var total: Int64 = 0
        while try drained({
            guard let data = try handle.read(upToCount: size), !data.isEmpty else { return false }
            try body(data); total += Int64(data.count)
            return true
        }) {}
        return total
    }

    /// The next chunk of `handle`, `size` bytes at most; empty at the end. For
    /// callers that pull chunks one at a time (a stream's input). The chunk the
    /// caller keeps is its own; nothing else from the read stays in a pool.
    public static func next(_ handle: FileHandle, size: Int) throws -> Data {
        precondition(size > 0)
        return try drained { try handle.read(upToCount: size) ?? Data() }
    }

    #if canImport(ObjectiveC)
    private static func drained<T>(_ body: () throws -> T) rethrows -> T { try autoreleasepool(invoking: body) }
    #else
    private static func drained<T>(_ body: () throws -> T) rethrows -> T { try body() }
    #endif
}
