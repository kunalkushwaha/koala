import Foundation
import Testing
@testable import KoalaSystem

// C38 (#217): each manager.log line says when it was written (UTC, ms), so a
// sleep, a wake and what followed can be put in order.

@Test func aManagerLogLineStartsWithItsUTCTime() {
    let date = Date(timeIntervalSince1970: 1_794_055_144.717_9)  // 2026-11-07T12:39:04.7179Z
    #expect(ManagerLog.line("host routes uncertain (system sleep): sessions suspended", at: date)
        == "2026-11-07T12:39:04.717Z [koala-manager] host routes uncertain (system sleep): sessions suspended\n")
}

@Test func aManagerLogTimeIsPaddedAndRoundedDown() {
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 1_794_009_600.009_99)) == "2026-11-07T00:00:00.009Z")
    // The last millisecond of a day doesn't round up into the next.
    #expect(ManagerLog.timestamp(Date(timeIntervalSince1970: 1_794_095_999.999_9)) == "2026-11-07T23:59:59.999Z")
}
