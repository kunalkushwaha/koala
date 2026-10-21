import Foundation
@testable import KoalaNetwork
import KoalaSystem
import Testing

// L01B4: the network host side on Linux.

/// The broker channel must wake a blocked reader when the other end closes
/// (koala-net notices a dead koala-broker this way): a datagram pair does on
/// Darwin, a sequenced-packet pair on Linux (L01A amendment 3). The read
/// then fails with ECONNRESET on Darwin and reads as end of file on Linux
/// (L01D, measured on macOS 26.4.1).
@Test func theBrokerChannelReportsAClosedPeer() throws {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, BrokerSupervisor.channelSocketType, 0, &pair) == 0)
    defer { LibC.close(pair[0]) }
    #if !canImport(Darwin)
    #expect(BrokerSupervisor.channelSocketType == LibC.sequencedPacketSocket)
    #endif
    LibC.close(pair[1])
    var item = pollfd(fd: pair[0], events: Int16(POLLIN), revents: 0)
    #expect(poll(&item, 1, 2_000) == 1, "the closed peer wakes the reader")
    var byte: UInt8 = 0
    let count = LibC.read(pair[0], &byte, 1)
    #if canImport(Darwin)
    let failure = errno
    #expect(count == -1 && failure == ECONNRESET, "and fails as reset: \(count), errno \(failure)")
    #else
    #expect(count == 0, "and reads as end of file")
    #endif
}

#if !canImport(Darwin)
/// L01B4, L04B3: the default checks refuse a process without Koala's
/// confinement (the test process is one): the helper's check is real since
/// L04B3; the broker's still refuses every broker until L04B4.
@Test func linuxDefaultConfinementChecksRefuse() {
    let reason = "confinement checks are not available on this host yet"
    #expect(throws: NetworkProviderError.helperFailed(
        "helper is not confined: the process has no Koala confinement (no_new_privs and its seccomp filter)")) {
        try NetworkHelperConfinement.verify(pid: getpid())
    }
    #expect(throws: BrokerHostError.unavailable("koala-broker is not confined: \(reason)")) {
        try BrokerConfinement.verify(pid: getpid())
    }
}
#endif

/// L01C5: with no route observer, the classification knows only the
/// protected pool; the manager pairs it with an `uncertain` event.
@Test func unobservedRoutesKnowOnlyTheProtectedPool() {
    let value = HostRouteClassification.unobserved
    #expect(value.prohibitedPrefixes.isEmpty && value.hostPrefixes.isEmpty && value.vpnInterfaces.isEmpty)
    #expect(value.protectedPrefixes == ["192.168.127.0/24"])
    #expect(HostRouteClassification.protectedPool == ["192.168.127.0/24"])
}
