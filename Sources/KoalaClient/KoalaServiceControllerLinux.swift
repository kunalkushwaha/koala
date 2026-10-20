#if !canImport(Darwin)
import Foundation

/// L01C4: there is no installed Koala service on Linux yet (the systemd
/// controller is L06), so every operation refuses with one line.
public struct KoalaServiceController: Sendable {
    public static let label = "dev.koala.manager"
    static let unavailable = ServiceControlError.notInstalled("the Koala service is not available on Linux yet")

    public init() {}

    public func verify() throws -> KoalaServiceInstallation { throw Self.unavailable }
    public func kickstart() throws { throw Self.unavailable }
    public func terminate() throws { throw Self.unavailable }
}
#endif
