// L21 (#509): the CLI's per-user state on Linux is under Koala's XDG data
// folder, the default install root, not the Mac's folder.
#if os(Linux)
import Foundation
import Testing
import KoalaSystem

private let home = URL(fileURLWithPath: "/home/someone", isDirectory: true)

@Test func theDataFolderIsUnderXDGDataHomeWhenItIsAbsolute() {
    #expect(UserDataDirectory.koala(environment: ["XDG_DATA_HOME": "/srv/data"], home: home).path == "/srv/data/koala")
}

@Test func theDataFolderDefaultsToLocalShareWithoutAnAbsoluteXDGDataHome() {
    #expect(UserDataDirectory.koala(environment: [:], home: home).path == "/home/someone/.local/share/koala")
    // The XDG spec ignores a relative path.
    #expect(UserDataDirectory.koala(environment: ["XDG_DATA_HOME": "data"], home: home).path
            == "/home/someone/.local/share/koala")
    #expect(UserDataDirectory.koala(environment: ["XDG_DATA_HOME": ""], home: home).path
            == "/home/someone/.local/share/koala")
}

@Test func theLegacyFolderIsTheMacStyleOneRc3Used() {
    #expect(UserDataDirectory.legacyCLIRoot(home: home).path == "/home/someone/Library/Application Support/Koala")
    #expect(UserDataDirectory.legacyCLIEntries == ["templates", "cli-transfers"])
}
#endif
