// Moved unchanged from KoalaServiceController.swift (L01C4): the error and
// installation types are portable; the launchd controller is macOS-only.

public enum ServiceControlError: Error, Equatable, Sendable {
    case notInstalled(String)
    case untrusted(String)
    case launchd(String)
}

public struct KoalaServiceInstallation: Equatable, Sendable {
    public let executable: String
    public let configuration: String
}
