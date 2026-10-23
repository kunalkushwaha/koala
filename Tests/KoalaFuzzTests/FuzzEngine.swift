#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // L08G: swift-crypto on Linux, the same API
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// SplitMix64: a small, seeded, reproducible generator.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Byte-level mutations without coverage guidance (S02A's toolchain decision).
struct Mutator {
    static let dictionary: [[UInt8]] = [
        Array("[".utf8), Array("{".utf8), Array("\"".utf8), Array("\\u0000".utf8), Array(":".utf8),
        Array(",".utf8), Array("}".utf8), Array("]".utf8), Array("null".utf8), Array("1e999999".utf8),
        Array("-0".utf8), Array("18446744073709551616".utf8), Array("\"\":".utf8),
        Array("../".utf8), Array("/".utf8), Array("sha256:".utf8), Array("%00".utf8),
        [0x00], [0xFF], [0x7F], [0x80], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xFF, 0xFE],
        [0x00, 0x00, 0x00, 0x00], [0xFF, 0xFF, 0xFF, 0xFF], [0x00, 0x01, 0x11, 0x70], [0x7F, 0xFF, 0xFF, 0xFF],
    ]

    var random: SplitMix64
    let maximumBytes: Int

    mutating func mutate(_ seed: Data, other: Data) -> Data {
        var bytes = [UInt8](seed)
        for _ in 0..<(1 + Int(random.next() % 4)) { mutateOnce(&bytes, other: [UInt8](other)) }
        if bytes.count > maximumBytes { bytes.removeLast(bytes.count - maximumBytes) }
        return Data(bytes)
    }

    private mutating func index(_ count: Int) -> Int { count == 0 ? 0 : Int(random.next() % UInt64(count)) }

    private mutating func mutateOnce(_ bytes: inout [UInt8], other: [UInt8]) {
        switch random.next() % 10 {
        case 0 where !bytes.isEmpty:  // flip a bit
            bytes[index(bytes.count)] ^= UInt8(1 << (random.next() % 8))
        case 1 where !bytes.isEmpty:  // set a byte
            bytes[index(bytes.count)] = UInt8(truncatingIfNeeded: random.next())
        case 2:  // insert a dictionary token
            let token = Mutator.dictionary[index(Mutator.dictionary.count)]
            bytes.insert(contentsOf: token, at: index(bytes.count + 1))
        case 3 where !bytes.isEmpty:  // delete a range
            let start = index(bytes.count)
            bytes.removeSubrange(start..<min(bytes.count, start + 1 + index(16)))
        case 4 where !bytes.isEmpty:  // duplicate a range, many times
            let start = index(bytes.count)
            let piece = bytes[start..<min(bytes.count, start + 1 + index(8))]
            let repeats = [2, 16, 256, 4096][index(4)]
            bytes.insert(contentsOf: Array(repeating: Array(piece), count: repeats).joined(), at: start)
        case 5 where !other.isEmpty:  // splice from another seed
            let start = index(other.count)
            bytes.insert(contentsOf: other[start..<min(other.count, start + 1 + index(64))], at: index(bytes.count + 1))
        case 6 where bytes.count >= 4:  // rewrite a 4-byte big-endian length
            let at = index(bytes.count - 3)
            let value: UInt32 = [0, 1, 0x7FFF_FFFF, 0xFFFF_FFFF, UInt32(bytes.count), UInt32(bytes.count + 1)][index(6)]
            bytes.replaceSubrange(at..<(at + 4), with: withUnsafeBytes(of: value.bigEndian, Array.init))
        case 7 where bytes.count >= 2:  // rewrite a 2-byte big-endian length
            let at = index(bytes.count - 1)
            let value: UInt16 = [0, 1, 0xFFFF, 4097][index(4)]
            bytes.replaceSubrange(at..<(at + 2), with: withUnsafeBytes(of: value.bigEndian, Array.init))
        case 8:  // deep nesting
            let open = Array(repeating: [UInt8](index(2) == 0 ? "[".utf8 : "{\"a\":".utf8), count: [64, 129, 4096][index(3)]).joined()
            bytes.insert(contentsOf: open, at: index(bytes.count + 1))
        default:  // truncate
            if !bytes.isEmpty { bytes.removeLast(index(bytes.count) + 1) }
        }
    }
}

/// Resource oracles, read between inputs.
enum Oracles {
    static func residentBytes() -> UInt64 {
        #if !canImport(Darwin)
        // L08G: Linux's resident set, /proc/self/statm's second field (pages).
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
              let pages = statm.split(separator: " ").dropFirst().first.flatMap({ UInt64($0) }) else { return 0 }
        return pages * UInt64(sysconf(Int32(_SC_PAGESIZE)))
        #else
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.resident_size : 0
        #endif
    }

    static func openDescriptors() -> Int {
        (0..<min(Int(getdtablesize()), 4096)).reduce(0) { $0 + (fcntl(Int32($1), F_GETFD) != -1 ? 1 : 0) }
    }
}

/// Aborts the process when an input runs past its deadline, after saying which.
final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: UInt64 = .max
    private var label = ""

    init() {
        // The thread keeps the watchdog alive for the process's lifetime: an
        // unowned capture crashed once the campaign released it.
        let thread = Thread { [self] in
            while true {
                usleep(50_000)
                let (due, name) = self.lock.withLock { (self.deadline, self.label) }
                if DispatchTime.now().uptimeNanoseconds > due {
                    FileHandle.standardError.write(Data("FUZZ-FINDING hang: \(name) passed its deadline\n".utf8))
                    abort()
                }
            }
        }
        thread.start()
    }

    func arm(_ seconds: Double, label: String) {
        lock.withLock { deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9); self.label = label }
    }

    func disarm() { lock.withLock { deadline = .max } }
}

enum FuzzRepository {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Seeds and minimized findings: `fuzz/corpus/<target>/<sha256>`.
    static func corpus(_ target: String) -> [Data] {
        let directory = root.appendingPathComponent("fuzz/corpus/\(target)")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().compactMap { try? Data(contentsOf: directory.appendingPathComponent($0)) }
    }

    /// `target/sha256` of every open finding's input.
    static func openFindings() -> Set<String> {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("fuzz/findings.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let open = object["open"] as? [[String: Any]] else { return [] }
        return Set(open.compactMap { entry in
            guard let target = entry["target"] as? String, let input = entry["input"] as? String else { return nil }
            return "\(target)/\(input)"
        })
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The outcome compared by the determinism oracle.
func outcome(_ target: FuzzTarget, _ data: Data) -> String {
    do { return "ok:" + stableDescription(try target(data)) } catch { return "error:" + stableDescription(error) }
}

/// Object and pointer addresses differ between two equal results.
private let addressPattern = try! NSRegularExpression(pattern: "0x[0-9a-fA-F]+")

private func withoutAddresses(_ text: String) -> String {
    addressPattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "0x?")
}

/// A description that does not depend on dictionary or set iteration order,
/// which can differ between two equal values, or on addresses.
func stableDescription(_ value: Any, depth: Int = 0) -> String {
    let mirror = Mirror(reflecting: value)
    if String(describing: mirror.subjectType).contains("Pointer") { return "<pointer>" }  // e.g. Data's storage
    guard depth < 32, !mirror.children.isEmpty || mirror.displayStyle == .dictionary || mirror.displayStyle == .set
    else { return withoutAddresses(String(reflecting: value)) }
    let children = mirror.children.map { child -> String in
        let text = stableDescription(child.value, depth: depth + 1)
        return child.label.map { "\($0): \(text)" } ?? text
    }
    let name = String(describing: mirror.subjectType)
    switch mirror.displayStyle {
    case .dictionary, .set: return name + "{" + children.sorted().joined(separator: ", ") + "}"
    case .optional: return children.first ?? "nil"
    default: return name + "(" + children.joined(separator: ", ") + ")"
    }
}

#if !canImport(ObjectiveC)
/// L08G: Linux has no autorelease pools (no Objective-C runtime); the body
/// runs as it is.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }
#endif
