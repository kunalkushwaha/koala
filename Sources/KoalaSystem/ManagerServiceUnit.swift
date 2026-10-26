import Foundation

/// L06F2: the systemd `--user` unit that runs the installed manager on Linux,
/// the counterpart of the launchd job on macOS. One format, written by the
/// installer and checked by the service controller before any action.
///
/// Like the launchd job (RunAtLoad false, KeepAlive false), it is started on
/// demand (`systemctl --user start`), not at login, and never restarted by
/// systemd. `KillMode=process` is `AbandonProcessGroup`: a manager that exits
/// leaves its workers running. `Delegate=yes` gives the manager its cgroup
/// subtree for per-VM limits (L07).
public struct ManagerServiceUnit: Equatable, Sendable {
    public static let name = "koala-manager.service"
    static let marker = "# Koala manager, written by koala system install; do not edit."

    public let executable: String
    public let configuration: String
    public let log: String

    public init(executable: String, configuration: String, log: String) {
        self.executable = executable; self.configuration = configuration; self.log = log
    }

    public var text: String {
        """
        \(Self.marker)
        [Unit]
        Description=Koala manager

        [Service]
        Type=simple
        ExecStart=\(executable) --config \(configuration)
        StandardError=append:\(log)
        Restart=no
        KillMode=process
        Delegate=yes

        """
    }

    public enum Refusal: Error, Equatable, Sendable { case foreign(String) }

    /// The unit's executable, configuration and log, if it is exactly a unit
    /// this format writes (paths absolute, no quoting or escapes needed).
    public static func parse(_ text: String) throws -> ManagerServiceUnit {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.first == marker else { throw Refusal.foreign("not written by koala system install") }
        func value(_ key: String) throws -> String {
            let matches = lines.filter { $0.hasPrefix(key + "=") }
            guard matches.count == 1 else { throw Refusal.foreign("\(key) is missing or repeated") }
            return String(matches[0].dropFirst(key.count + 1))
        }
        let command = try value("ExecStart").split(separator: " ").map(String.init)
        guard command.count == 3, command[1] == "--config", command[0].hasPrefix("/"), command[2].hasPrefix("/") else {
            throw Refusal.foreign("ExecStart is not EXECUTABLE --config PATH")
        }
        let log = try value("StandardError")
        guard log.hasPrefix("append:/") else { throw Refusal.foreign("StandardError is not append:PATH") }
        guard try value("KillMode") == "process", try value("Delegate") == "yes", try value("Restart") == "no" else {
            throw Refusal.foreign("KillMode, Delegate or Restart differ")
        }
        let unit = ManagerServiceUnit(executable: command[0], configuration: command[2], log: String(log.dropFirst(7)))
        guard unit.text == text else { throw Refusal.foreign("it differs from the unit koala writes") }
        return unit
    }
}
