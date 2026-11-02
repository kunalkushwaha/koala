import Foundation
import Testing
@testable import KoalaClient

// C25 (#306): `--wait` sees a finished operation at most 100 ms late in its
// first 10 s, and at most 500 ms late after.

@Test func theGapsStartShortAndStayAtATenthOfASecond() {
    var gaps = [OperationWait.first]
    var elapsed = 0.0
    for _ in 0..<4 {
        elapsed += gaps.last!
        gaps.append(OperationWait.delay(after: gaps.last!, elapsed: elapsed))
    }
    #expect(gaps == [0.05, 0.1, 0.1, 0.1, 0.1])
}

@Test func noGapIsLongerThanATenthInTheFirstTenSeconds() {
    var gap = OperationWait.first
    var elapsed = 0.0
    while elapsed < 10 {
        gap = OperationWait.delay(after: gap, elapsed: elapsed)
        #expect(gap <= 0.1)
        elapsed += gap
    }
    // Whatever a caller passes, the next gap is at most the limit.
    #expect(OperationWait.delay(after: 2, elapsed: 1) == 0.1)
}

@Test func afterTenSecondsTheGapsGrowToHalfASecond() {
    #expect(OperationWait.delay(after: 0.1, elapsed: 10) == 0.2)
    #expect(OperationWait.delay(after: 0.2, elapsed: 10.2) == 0.4)
    #expect(OperationWait.delay(after: 0.4, elapsed: 10.6) == 0.5)
    #expect(OperationWait.delay(after: 0.5, elapsed: 600) == 0.5)
}
