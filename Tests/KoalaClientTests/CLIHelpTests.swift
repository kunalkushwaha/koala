import Foundation
import Testing
@testable import KoalaClient

// C13: the help covers every command and option the parser accepts, its
// examples parse, every page fits 80 columns, and help requests and usage
// errors reach the right page.

private func helpName(_ verb: String) -> String {
    guard let dash = verb.firstIndex(of: "-"), CLIArguments.groups.contains(String(verb[..<dash])) else {
        return verb
    }
    return verb.replacingCharacters(in: dash...dash, with: " ")
}

private func allPages() -> [String: String] {
    var pages = ["overview": CLIHelp.overview()]
    for name in CLIHelp.commands.map(\.name) + CLIHelp.groups.map(\.name) {
        pages[name] = CLIHelp.page(name)
    }
    return pages
}

/// The options `CLIArguments.parse` accepts, read from its source.
private func parserOptions() throws -> Set<String> {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/KoalaClient/CLISupport.swift")
    let text = try String(contentsOf: source, encoding: .utf8)
    let start = try #require(text.range(of: "public static func parse(_ arguments: [String])"))
    let end = try #require(text.range(of: "guard var verb", range: start.upperBound..<text.endIndex))
    let body = String(text[start.upperBound..<end.lowerBound])
    let regex = try NSRegularExpression(pattern: #""(--?[a-z][a-z0-9-]*)""#)
    let matches = regex.matches(in: body, range: NSRange(body.startIndex..., in: body))
    return Set(matches.compactMap { Range($0.range(at: 1), in: body).map { String(body[$0]) } })
}

@Test func everyCommandAndGroupHasHelp() throws {
    for verb in CLIArguments.verbs {
        #expect(CLIHelp.command(helpName(verb)) != nil, "no help for \(verb)")
    }
    #expect(CLIHelp.commands.count == CLIArguments.verbs.count)
    #expect(Set(CLIHelp.groups.map(\.name)) == CLIArguments.groups)
    for group in CLIHelp.groups {
        let parsed = Set(CLIArguments.verbs.filter { $0.hasPrefix(group.name + "-") }
            .map { String($0.dropFirst(group.name.count + 1)) })
        #expect(Set(group.subcommands) == parsed, "\(group.name)")
    }
    let listed = CLIHelp.sections.flatMap(\.names)
    let topLevel = Set(CLIArguments.verbs.map { helpName($0).split(separator: " ")[0] }.map(String.init))
    #expect(listed.count == Set(listed).count)
    #expect(Set(listed) == topLevel)
}

@Test func everyParserOptionIsDocumented() throws {
    let documented = Set((CLIHelp.commands.flatMap(\.options) + CLIHelp.globalOptions).flatMap { option in
        option.flag.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init).filter { $0.hasPrefix("-") }
    })
    // Spellings of documented options: -i and -t together, and `--` before ARGV.
    let aliases: Set<String> = ["-it", "-ti"]
    let accepted = try parserOptions()
    #expect(accepted.count > 40)
    #expect(accepted.subtracting(documented).subtracting(aliases).isEmpty,
            "undocumented: \(accepted.subtracting(documented).subtracting(aliases).sorted())")
    #expect(documented.subtracting(accepted).subtracting(["-h", "--help", "--version"]).isEmpty,
            "documented but not parsed: \(documented.subtracting(accepted).sorted())")
}

@Test func everyExampleParsesAndLeadsToItsPage() throws {
    for command in CLIHelp.commands {
        #expect(!command.examples.isEmpty, "\(command.name) has no example")
        for example in command.examples {
            #expect(example.hasPrefix("koala ") && !example.contains("\"") && !example.contains("'"))
            let line = example.components(separatedBy: " < ")[0].components(separatedBy: " > ")[0]
            let arguments = line.split(separator: " ").dropFirst().map(String.init)
            #expect(throws: Never.self, "\(example)") { _ = try CLIArguments.parse(arguments) }
            #expect(CLIHelp.request(["--help"] + arguments) == .page(command.name), "\(example)")
        }
    }
}

@Test func everyPageFitsEightyColumns() {
    for (name, page) in allPages() {
        for line in page.split(separator: "\n", omittingEmptySubsequences: false) {
            #expect(line.count <= CLIHelp.width, "\(name): \(line)")
            #expect(!line.contains("\t") && !line.hasSuffix(" "), "\(name): '\(line)'")
        }
    }
    for command in CLIHelp.commands {
        for example in command.examples {
            #expect(example.count + 2 <= CLIHelp.width, "an example must not wrap: \(example)")
        }
    }
}

@Test func helpRequestsReachTheRightPage() {
    #expect(CLIHelp.request([]) == nil)
    #expect(CLIHelp.request(["list"]) == nil)
    #expect(CLIHelp.request(["--help"]) == .overview)
    #expect(CLIHelp.request(["-h"]) == .overview)
    #expect(CLIHelp.request(["help"]) == .overview)
    #expect(CLIHelp.request(["--json", "--help"]) == .overview)
    #expect(CLIHelp.request(["run", "--help"]) == .page("run"))
    #expect(CLIHelp.request(["--socket", "/tmp/s", "volume", "--help"]) == .page("volume"))
    #expect(CLIHelp.request(["volume", "create", "-h"]) == .page("volume create"))
    #expect(CLIHelp.request(["volume", "nope", "--help"]) == .page("volume"))
    #expect(CLIHelp.request(["help", "volume", "create"]) == .page("volume create"))
    #expect(CLIHelp.request(["help", "volume"]) == .page("volume"))
    #expect(CLIHelp.request(["help", "nope"]) == .unknownTopic("nope"))
    #expect(CLIHelp.request(["help", "volume", "nope"]) == .unknownTopic("volume nope"))
    #expect(CLIHelp.request(["help", "run", "extra"]) == .unknownTopic("run extra"))
    // After `--`, a --help belongs to the workload.
    #expect(CLIHelp.request(["exec", "dev", "--", "ls", "--help"]) == nil)
    #expect(CLIHelp.request(["run", "--image", "x", "--", "help"]) == nil)
}

@Test func parserNamesTheCommandProblem() {
    #expect(throws: CLIUsageError.noCommand) { _ = try CLIArguments.parse([]) }
    #expect(throws: CLIUsageError.noCommand) { _ = try CLIArguments.parse(["--json"]) }
    #expect(throws: CLIUsageError.unknownCommand("foo")) { _ = try CLIArguments.parse(["foo"]) }
    #expect(throws: CLIUsageError.needsSubcommand("volume")) { _ = try CLIArguments.parse(["volume"]) }
    #expect(throws: CLIUsageError.unknownCommand("volume nope")) { _ = try CLIArguments.parse(["volume", "nope"]) }
}

@Test func usageErrorsAreShortAndPointToThePage() {
    let synopsis = CLIHelp.usageError("volume create NAME --size <n>MiB|<n>GiB",
                                      arguments: ["volume", "create", "data"])
    #expect(synopsis == ["koala volume create: missing or unexpected arguments.",
                         "Usage:  koala volume create NAME --size SIZE",
                         "Run 'koala volume create --help' for more information."])
    let plain = CLIHelp.usageError("list takes no argument", arguments: ["list", "extra"])
    #expect(plain == ["koala: list takes no argument", "Run 'koala list --help' for more information."])
    let unknown = CLIHelp.usageError("unknown option --bogus", arguments: ["--bogus"])
    #expect(unknown == ["koala: unknown option --bogus", "Run 'koala --help' for more information."])
    // Workload arguments after `--` never pick the page.
    let workload = CLIHelp.usageError("--detach excludes -i and -t",
                                      arguments: ["run", "-it", "--detach", "--", "volume"])
    #expect(workload.last == "Run 'koala run --help' for more information.")
}

// C13A: Docker-style aliases behave exactly as their commands.
@Test func aliasesParseExactlyAsTheirCommands() throws {
    let pairs: [([String], [String])] = [
        (["ps"], ["list"]), (["ls"], ["list"]), (["images"], ["image", "list"]),
        (["image", "ls"], ["image", "list"]), (["volume", "ls"], ["volume", "list"]),
    ]
    for (alias, command) in pairs {
        #expect(try CLIArguments.parse(alias) == CLIArguments.parse(command), "\(alias)")
        #expect(try CLIArguments.parse(alias + ["--json"]) == CLIArguments.parse(command + ["--json"]), "\(alias)")
        #expect(try CLIArguments.parse(["--socket", "/tmp/s"] + alias) == CLIArguments.parse(["--socket", "/tmp/s"] + command))
        #expect(throws: CLIUsageError.self, "\(alias) keeps its command's checks") {
            _ = try CLIArguments.parse(alias + ["extra"])
        }
    }
    // Only the command word is an alias: a workload's `ps` stays an argument.
    let exec = try CLIArguments.parse(["exec", "dev", "--", "ps"])
    #expect(exec.verb == "exec" && exec.arguments == ["dev", "ps"])
    #expect(throws: CLIUsageError.unknownCommand("secret ls")) { _ = try CLIArguments.parse(["secret", "ls"]) }
}

@Test func aliasesAreShownAndReachTheirPages() {
    #expect(CLIHelp.overview().contains("  list (ls, ps)"))
    #expect(CLIHelp.page("image")?.contains("  list (ls)") == true)
    #expect(CLIHelp.page("volume")?.contains("  list (ls)") == true)
    #expect(CLIHelp.page("list")?.contains("Aliases:\n  koala ls, koala ps") == true)
    #expect(CLIHelp.page("image list")?.contains("koala image ls, koala images") == true)
    #expect(CLIHelp.page("volume list")?.contains("koala volume ls") == true)
    #expect(CLIHelp.request(["ps", "--help"]) == .page("list"))
    #expect(CLIHelp.request(["ls", "-h"]) == .page("list"))
    #expect(CLIHelp.request(["images", "--help"]) == .page("image list"))
    #expect(CLIHelp.request(["help", "images"]) == .page("image list"))
    #expect(CLIHelp.request(["help", "image", "ls"]) == .page("image list"))
    #expect(CLIHelp.request(["volume", "ls", "--help"]) == .page("volume list"))
    #expect(CLIHelp.request(["help", "ps"]) == .page("list"))
    #expect(CLIHelp.usageError("list takes no argument", arguments: ["ps", "extra"]).last
            == "Run 'koala list --help' for more information.")
}

// C13B: the mascot appears only when asked for, above an unchanged overview.
@Test func mascotSitsAboveAnUnchangedOverview() {
    let plain = CLIHelp.overview()
    #expect(CLIHelp.overview(mascot: false) == plain)
    #expect(CLIHelp.overview(mascot: true) == CLIHelp.mascot + "\n\n" + plain)
    #expect(plain.hasPrefix("Usage:  koala"))
    let lines = CLIHelp.mascot.split(separator: "\n", omittingEmptySubsequences: false)
    #expect((6...16).contains(lines.count), "\(lines.count) lines")
    // Braille dots only (U+2800 is a blank cell), at most 40 columns.
    #expect(lines.allSatisfy { $0.count <= 40 && $0.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) } })
}

// L09B (from L01C4): the help names the host as each platform does: "your Mac"
// on macOS; on Linux "this computer", and no page says "Mac".
@Test func helpNamesThisPlatformsHost() {
    #if canImport(Darwin)
    #expect(CLIHelp.overview().contains("Run AI agents and other Linux workloads, each in its own VM on your Mac."))
    #else
    #expect(CLIHelp.overview().contains("Run AI agents and other Linux workloads, each in its own VM on this computer."))
    for (name, page) in allPages() {
        #expect(!page.contains("Mac"), "\(name) names the Mac on Linux")
    }
    #endif
}
