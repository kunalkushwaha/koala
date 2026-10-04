import Darwin
import Foundation
import Security

// W07B3B: control of the one installed manager job. Installation and
// removal of the job are R02's; this only verifies and signals it.

public enum ServiceControlError: Error, Equatable, Sendable {
    case notInstalled(String)
    case untrusted(String)
    case launchd(String)
}

public struct KoalaServiceInstallation: Equatable, Sendable {
    public let executable: String
    public let configuration: String
}

public struct KoalaServiceController: Sendable {
    public static let label = "dev.koala.manager"
    public static let codeIdentifier = "dev.koala.manager"

    public static var installedPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    let plist: URL
    let expectedIdentifier: String
    let launchctl: @Sendable ([String]) -> (Int32, String)

    /// The fixed installed job: no user-supplied label or executable.
    public init() {
        self.init(plist: Self.installedPlist, expectedIdentifier: Self.codeIdentifier,
                  launchctl: Self.runLaunchctl)
    }

    init(plist: URL, expectedIdentifier: String,
         launchctl: @escaping @Sendable ([String]) -> (Int32, String)) {
        self.plist = plist; self.expectedIdentifier = expectedIdentifier; self.launchctl = launchctl
    }

    /// Verifies the plist and the executable it names before any action.
    public func verify() throws -> KoalaServiceInstallation {
        var info = stat()
        guard lstat(plist.path, &info) == 0 else {
            throw ServiceControlError.notInstalled("no \(plist.path)")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw ServiceControlError.untrusted("the job plist is not a private regular file")
        }
        guard let data = FileManager.default.contents(atPath: plist.path),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any] else {
            throw ServiceControlError.untrusted("the job plist is unreadable")
        }
        guard object["Label"] as? String == Self.label else {
            throw ServiceControlError.untrusted("the job label is not \(Self.label)")
        }
        guard let arguments = object["ProgramArguments"] as? [String], arguments.count == 3,
              arguments[0].hasPrefix("/"), arguments[1] == "--config", arguments[2].hasPrefix("/") else {
            throw ServiceControlError.untrusted("the job arguments are not [executable, --config, path]")
        }
        // Workers outlive a manager exit only if launchd leaves the group.
        guard object["AbandonProcessGroup"] as? Bool == true else {
            throw ServiceControlError.untrusted("the job does not set AbandonProcessGroup")
        }
        try Self.verifyExecutable(arguments[0], identifier: expectedIdentifier)
        return KoalaServiceInstallation(executable: arguments[0], configuration: arguments[2])
    }

    static func verifyExecutable(_ path: String, identifier: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0, info.st_mode & 0o100 != 0 else {
            throw ServiceControlError.untrusted("the manager executable is not a private executable file")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil)
                == errSecSuccess else {
            throw ServiceControlError.untrusted("the manager executable's signature is invalid")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              values[kSecCodeInfoIdentifier as String] as? String == identifier else {
            throw ServiceControlError.untrusted("the manager executable is not \(identifier)")
        }
    }

    var target: String { "gui/\(getuid())/\(Self.label)" }

    public func kickstart() throws {
        _ = try verify()
        let (status, output) = launchctl(["kickstart", target])
        guard status == 0 else {
            throw ServiceControlError.notInstalled("launchd has no loaded job \(target): \(output)")
        }
    }

    public func terminate() throws {
        _ = try verify()
        let (status, output) = launchctl(["kill", "SIGTERM", target])
        guard status == 0 else { throw ServiceControlError.launchd("terminate failed: \(output)") }
    }

    static let runLaunchctl: @Sendable ([String]) -> (Int32, String) = { arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        guard (try? process.run()) != nil else { return (127, "launchctl unavailable") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
