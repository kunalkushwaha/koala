#if !canImport(Darwin)
import Crypto
import Foundation
import KoalaSystem

/// L06F2: control of the one installed manager service on Linux, the systemd
/// user unit `koala system install` writes (ManagerServiceUnit). Before any
/// action it checks the unit and the executable it names: both private, the
/// unit exactly the installer's, and the executable's SHA-256 the
/// configuration's `workerCodeIdentifier` (Linux has no code signature).
public struct KoalaServiceController: Sendable {
    public static let label = "dev.koala.manager"

    public static var installedUnit: URL {
        let config = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config").path
        return URL(fileURLWithPath: config + "/systemd/user/" + ManagerServiceUnit.name)
    }

    let unit: URL
    let systemctl: @Sendable ([String]) -> (Int32, String)

    public init() { self.init(unit: Self.installedUnit, systemctl: Self.runSystemctl) }

    init(unit: URL, systemctl: @escaping @Sendable ([String]) -> (Int32, String)) {
        self.unit = unit; self.systemctl = systemctl
    }

    public func verify() throws -> KoalaServiceInstallation {
        var info = stat()
        guard lstat(unit.path, &info) == 0 else { throw ServiceControlError.notInstalled("no \(unit.path)") }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              let data = FileManager.default.contents(atPath: unit.path) else {
            throw ServiceControlError.untrusted("the service unit is not a private regular file")
        }
        let parsed: ManagerServiceUnit
        do { parsed = try ManagerServiceUnit.parse(String(decoding: data, as: UTF8.self)) } catch {
            throw ServiceControlError.untrusted("the service unit is not one koala system install wrote")
        }
        try Self.verifyExecutable(parsed.executable, configuration: parsed.configuration)
        return KoalaServiceInstallation(executable: parsed.executable, configuration: parsed.configuration)
    }

    /// A private executable whose SHA-256 is the configuration's worker identity.
    static func verifyExecutable(_ path: String, configuration: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0, info.st_mode & 0o100 != 0 else {
            throw ServiceControlError.untrusted("the manager executable is not a private executable file")
        }
        guard let data = FileManager.default.contents(atPath: configuration),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identity = object["workerCodeIdentifier"] as? String, identity.hasPrefix("sha256:") else {
            throw ServiceControlError.untrusted("the manager configuration names no executable digest")
        }
        guard let contents = FileManager.default.contents(atPath: path),
              "sha256:" + SHA256.hash(data: contents).map({ String(format: "%02x", $0) }).joined() == identity else {
            throw ServiceControlError.untrusted("the manager executable does not match its configuration's digest")
        }
    }

    public func kickstart() throws {
        _ = try verify()
        let (status, output) = systemctl(["start", ManagerServiceUnit.name])
        guard status == 0 else { throw ServiceControlError.notInstalled("systemd did not start \(ManagerServiceUnit.name): \(output)") }
    }

    public func terminate() throws {
        _ = try verify()
        let (status, output) = systemctl(["kill", "--signal=SIGTERM", "--kill-whom=main", ManagerServiceUnit.name])
        guard status == 0 else { throw ServiceControlError.launchd("terminate failed: \(output)") }
    }

    /// True when systemd reports the manager exited with a failure.
    public func exitedWithFailure() -> Bool {
        systemctl(["show", "--property=ActiveState", "--value", ManagerServiceUnit.name]).1 == "failed"
    }

    static let runSystemctl: @Sendable ([String]) -> (Int32, String) = { arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemctl")
        process.arguments = ["--user"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        guard (try? process.run()) != nil else { return (127, "systemctl unavailable") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
#endif
