import Foundation
import KoalaRuntime
import Testing

@Test func hostPowerMessagesAcknowledgeSleepWithoutVetoAndReportWake() {
    let canSleep = HostPowerMessage(0xe000_0270)
    let willSleep = HostPowerMessage(0xe000_0280)
    let poweredOn = HostPowerMessage(0xe000_0300)
    let willNotSleep = HostPowerMessage(0xe000_0290)
    let willPowerOn = HostPowerMessage(0xe000_0320)

    #expect(canSleep == .canSystemSleep && canSleep.requiresAcknowledgement)
    #expect(canSleep.event == nil)
    #expect(willSleep == .systemWillSleep && willSleep.requiresAcknowledgement)
    #expect(willSleep.event == .willSleep)
    #expect(poweredOn == .systemHasPoweredOn && !poweredOn.requiresAcknowledgement)
    #expect(poweredOn.event == .hasPoweredOn)
    for other in [willNotSleep, willPowerOn, HostPowerMessage(0)] {
        #expect(other == .other && !other.requiresAcknowledgement && other.event == nil)
    }
}

@Test func hostPowerEventCapturesBothHostClocks() {
    let first = HostPowerEvent.capture(.hasPoweredOn)
    let second = HostPowerEvent.capture(.hasPoweredOn)
    #expect(second.absoluteNanoseconds >= first.absoluteNanoseconds)
    #expect(second.continuousNanoseconds >= first.continuousNanoseconds)
    // Continuous time includes all sleep since boot, so it never trails absolute time.
    #expect(first.continuousNanoseconds >= first.absoluteNanoseconds)
}

// L01C2: registers a real IOKit observer (macOS-only; Linux: L06).
#if canImport(Darwin)
@Test func hostPowerObserverRegistersIdempotentlyAndStops() throws {
    let observer = HostPowerObserver { _ in }
    try observer.start()
    try observer.start()
    observer.stop()
    observer.stop()
    try observer.start()
    observer.stop()
}
#endif

@Test func hostResumeDetectorReportsOnlySleepGrowthAboveThreshold() {
    var detector = HostResumeDetector(thresholdNanoseconds: 1_000_000_000)
    #expect(detector.sample(sleepSinceBoot: 50_000_000_000) == nil)
    // Awake: total sleep since boot is unchanged.
    #expect(detector.sample(sleepSinceBoot: 50_000_000_000) == nil)
    // Sub-threshold divergence (clock granularity) is not a resume.
    #expect(detector.sample(sleepSinceBoot: 50_400_000_000) == nil)
    // A dark or full wake after 90 s asleep is reported once.
    #expect(detector.sample(sleepSinceBoot: 140_400_000_000) == 90_000_000_000)
    #expect(detector.sample(sleepSinceBoot: 140_400_000_000) == nil)
    // A decreasing sample never produces a resume or resets the baseline.
    #expect(detector.sample(sleepSinceBoot: 100_000_000_000) == nil)
    #expect(detector.sample(sleepSinceBoot: 142_000_000_000) == 1_600_000_000)
}

@Test func hostPowerEventExposesSleepSinceBoot() {
    let event = HostPowerEvent(
        kind: .resumed, wallTime: Date(), absoluteNanoseconds: 10,
        continuousNanoseconds: 25, sleptNanoseconds: 15)
    #expect(event.sleepSinceBootNanoseconds == 15 && event.sleptNanoseconds == 15)
}
