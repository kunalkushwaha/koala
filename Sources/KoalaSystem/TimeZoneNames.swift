// L01B1: time-zone abbreviations as macOS prints them. Darwin's TimeZone
// takes them from the tz database (JST, EDT, IST); Foundation on Linux takes
// them from ICU, which gives "GMT+9" for every zone without a common English
// name. On Linux the tz database's own name is read from the zone's TZif file.
import Foundation

/// The abbreviation for `zone` at `date`, as macOS's `TimeZone` gives it.
/// Darwin: `zone.abbreviation(for:)`. Linux: the same, except that where it
/// is only a GMT offset the tz database's name is used, unless that name is
/// itself numeric ("+04"), for which macOS also prints the GMT offset.
public func zoneAbbreviation(_ zone: TimeZone, at date: Date) -> String? {
    #if canImport(Darwin)
    zone.abbreviation(for: date)
    #else
    let foundation = zone.abbreviation(for: date)
    guard let foundation, foundation.hasPrefix("GMT"), foundation != "GMT",
          let name = tzdataAbbreviation(zone.identifier, at: date),
          let first = name.unicodeScalars.first, CharacterSet.letters.contains(first) else {
        return foundation
    }
    return name
    #endif
}

/// The tz database's abbreviation for `identifier` at `date`, read from its
/// TZif file under `zoneinfo` (RFC 8536). Nil when the identifier is not a
/// plain relative zone name, the file is missing or malformed, or the date is
/// past the file's last transition and its rule has daylight time.
public func tzdataAbbreviation(
    _ identifier: String, at date: Date, zoneinfo: String = "/usr/share/zoneinfo"
) -> String? {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_+-/")
    let parts = identifier.split(separator: "/", omittingEmptySubsequences: false)
    guard !identifier.isEmpty, identifier.utf8.count <= 255,
          identifier.unicodeScalars.allSatisfy({ allowed.contains($0) }),
          !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
          let data = FileManager.default.contents(atPath: zoneinfo + "/" + identifier),
          data.count <= 1 << 20, let file = TZif(Array(data)) else { return nil }
    return file.abbreviation(at: Int64(date.timeIntervalSince1970.rounded(.down)))
}

/// The parts of a TZif file needed to name the local time type at an instant.
private struct TZif {
    let times: [Int64]
    let indices: [Int]
    let designationIndices: [Int]
    let designations: [UInt8]
    let footer: String

    init?(_ bytes: [UInt8]) {
        func unsigned(_ at: Int, _ size: Int) -> UInt64? {
            guard at >= 0, at + size <= bytes.count else { return nil }
            return bytes[at..<at + size].reduce(0) { $0 << 8 | UInt64($1) }
        }
        // Counts: isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt.
        func header(_ at: Int) -> (version: UInt8, counts: [Int])? {
            guard at + 44 <= bytes.count, bytes[at..<at + 4].elementsEqual("TZif".utf8) else { return nil }
            var counts: [Int] = []
            for index in 0..<6 {
                guard let count = unsigned(at + 20 + 4 * index, 4), count <= 1 << 16 else { return nil }
                counts.append(Int(count))
            }
            return (bytes[at + 4], counts)
        }
        func length(_ counts: [Int], _ timeSize: Int) -> Int {
            counts[3] * timeSize + counts[3] + counts[4] * 6 + counts[5] + counts[2] * (timeSize + 4)
                + counts[1] + counts[0]
        }
        guard let first = header(0) else { return nil }
        var start = 44, timeSize = 4, counts = first.counts
        if first.version >= UInt8(ascii: "2") {
            guard let second = header(44 + length(first.counts, 4)) else { return nil }
            start = 88 + length(first.counts, 4)
            timeSize = 8
            counts = second.counts
        }
        let (timeCount, typeCount, characterCount) = (counts[3], counts[4], counts[5])
        let end = start + length(counts, timeSize)
        guard typeCount > 0, end <= bytes.count else { return nil }

        var cursor = start
        var times: [Int64] = []
        for _ in 0..<timeCount {
            let raw = unsigned(cursor, timeSize)!
            times.append(timeSize == 8 ? Int64(bitPattern: raw) : Int64(Int32(truncatingIfNeeded: raw)))
            cursor += timeSize
        }
        let indices = bytes[cursor..<cursor + timeCount].map(Int.init)
        cursor += timeCount
        var designationIndices: [Int] = []
        for _ in 0..<typeCount {
            designationIndices.append(Int(bytes[cursor + 5]))
            cursor += 6
        }
        let designations = Array(bytes[cursor..<cursor + characterCount])
        guard indices.allSatisfy({ $0 < typeCount }),
              designationIndices.allSatisfy({ $0 < characterCount }),
              zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }

        var footer = ""
        if timeSize == 8, end < bytes.count, bytes[end] == 0x0a,
           let close = bytes[(end + 1)...].firstIndex(of: 0x0a) {
            footer = String(decoding: bytes[(end + 1)..<close], as: UTF8.self)
        }
        (self.times, self.indices, self.designationIndices, self.designations, self.footer) =
            (times, indices, designationIndices, designations, footer)
    }

    func abbreviation(at instant: Int64) -> String? {
        // RFC 8536 3.3: the footer describes instants after the last transition.
        if !footer.isEmpty, times.last.map({ instant >= $0 }) ?? true {
            return Self.standardOnly(footer)
        }
        var type = 0
        if let index = times.lastIndex(where: { $0 <= instant }) { type = indices[index] }
        let from = designationIndices[type]
        let to = designations[from...].firstIndex(of: 0) ?? designations.endIndex
        let name = String(decoding: designations[from..<to], as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    /// The name in a POSIX TZ string with no daylight time ("JST-9",
    /// "<+0530>-5:30"); nil for one with daylight time ("EST5EDT,...").
    static func standardOnly(_ rule: String) -> String? {
        var rest = Substring(rule)
        let name: Substring
        if rest.hasPrefix("<") {
            guard let close = rest.firstIndex(of: ">") else { return nil }
            name = rest[rest.index(after: rest.startIndex)..<close]
            rest = rest[rest.index(after: close)...]
        } else {
            name = rest.prefix(while: { $0.isLetter })
            rest = rest.dropFirst(name.count)
        }
        guard !name.isEmpty, rest.allSatisfy({ "+-0123456789:".contains($0) }) else { return nil }
        return String(name)
    }
}
