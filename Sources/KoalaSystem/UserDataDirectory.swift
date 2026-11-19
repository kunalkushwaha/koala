#if os(Linux)
import Foundation

/// L21 (#509): Koala's per-user data folder on Linux, chosen as the install
/// layout chooses it (L06F2): `$XDG_DATA_HOME/koala` when that is an absolute
/// path, else `~/.local/share/koala`. The CLI keeps its own state (downloaded
/// templates, transfer state) under it, so it is inside the default install
/// root and `koala system uninstall --purge` removes it with the rest.
public enum UserDataDirectory {
    public static func koala(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let data = environment["XDG_DATA_HOME"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? home.appendingPathComponent(".local/share", isDirectory: true)
        return data.appendingPathComponent("koala", isDirectory: true)
    }

    /// Where 0.1.0-rc.3 and earlier kept the CLI's state on Linux, by
    /// mistake: the Mac's folder (#509).
    public static func legacyCLIRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Koala", isDirectory: true)
    }

    /// The legacy folder's entries that were Koala's.
    public static let legacyCLIEntries = ["templates", "cli-transfers"]
}
#endif
