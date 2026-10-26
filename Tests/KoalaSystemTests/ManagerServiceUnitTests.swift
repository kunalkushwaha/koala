// L06F2: the manager's systemd user unit: written and read back exactly, and
// anything else refused.
import Foundation
import KoalaSystem
import Testing

private let unit = ManagerServiceUnit(executable: "/home/u/.local/share/koala/versions/1.0.0/koala-manager",
                                      configuration: "/home/u/.local/share/koala/manager.json",
                                      log: "/home/u/.local/share/koala/logs/manager.log")

@Test func theUnitRoundTripsAndSaysWhatItMeans() throws {
    #expect(try ManagerServiceUnit.parse(unit.text) == unit)
    let lines = unit.text.split(separator: "\n").map(String.init)
    for line in ["ExecStart=/home/u/.local/share/koala/versions/1.0.0/koala-manager --config /home/u/.local/share/koala/manager.json",
                 "StandardError=append:/home/u/.local/share/koala/logs/manager.log",
                 "Restart=no", "KillMode=process", "Delegate=yes", "Type=simple"] {
        #expect(lines.contains(line), "\(line)")
    }
    #expect(!unit.text.contains("[Install]"), "started on demand, never at login")
}

@Test func anyOtherUnitIsRefused() {
    let edits: [(String, String)] = [
        ("# Koala manager, written by koala system install; do not edit.", "# my unit"),
        ("KillMode=process", "KillMode=control-group"),
        ("Delegate=yes", "Delegate=no"),
        ("Restart=no", "Restart=always"),
        (" --config ", " --config /tmp/other --config "),
        ("Type=simple", "Type=simple\nExecStartPre=/bin/sh -c id"),
        ("ExecStart=/home", "ExecStart=home"),
        ("StandardError=append:/", "StandardError=journal:/"),
    ]
    for (from, to) in edits {
        #expect(throws: ManagerServiceUnit.Refusal.self, "\(to)") {
            _ = try ManagerServiceUnit.parse(unit.text.replacingOccurrences(of: from, with: to))
        }
    }
    #expect(throws: ManagerServiceUnit.Refusal.self) { _ = try ManagerServiceUnit.parse(unit.text + "Environment=X=1\n") }
    #expect(throws: ManagerServiceUnit.Refusal.self) { _ = try ManagerServiceUnit.parse("") }
}
