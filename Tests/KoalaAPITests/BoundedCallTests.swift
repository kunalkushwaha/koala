import Foundation
import Testing
@testable import KoalaAPI

/// W06D: a keychain call waiting on a macOS prompt is bounded; its late
/// result is discarded, and a prompt answered in time is used normally.
@Test func boundedCallReturnsInTimeAndAbandonsABlockedCall() {
    #expect(BoundedCall.run(seconds: 5) { 42 } == 42)
    let release = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let started = Date()
    let result = BoundedCall.run(seconds: 0.3) { () -> Int in
        release.wait(); finished.signal(); return 7
    }
    let waited = Date().timeIntervalSince(started)
    #expect(result == nil)
    #expect(waited >= 0.3 && waited < 2)
    // The abandoned call keeps running and completes later without effect.
    release.signal()
    #expect(finished.wait(timeout: .now() + 5) == .success)
}
