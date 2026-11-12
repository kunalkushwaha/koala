import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// W09A2A: volume/console/stats parsing, volume sizes, and the create
// authority flags rendered into the spec and shown before submission.

private func parse(_ line: String) throws -> ParsedCommand {
    try CLIArguments.parse(line.split(separator: " ").map(String.init))
}

@Test func volumeConsoleAndStatsParseStrictly() throws {
    let create = try parse("volume create data --size 8GiB")
    #expect(create.verb == "volume-create" && create.arguments == ["data"] && create.size == "8GiB")
    #expect(try parse("volume list --json").verb == "volume-list")
    #expect(try parse("volume rm data").verb == "volume-rm")
    #expect(try parse("console --follow dev").verb == "console")
    #expect(try parse("stats --json dev").verb == "stats")
    // W17: without a VM, every running VM; --follow applies to both forms.
    #expect(try parse("stats").arguments.isEmpty)
    #expect(try parse("stats --follow dev").follow)
    for bad in ["volume create data", "volume create data --size 64MiB", "volume create data --size 2TiB",
                "volume list dev", "console", "stats a b", "stop --follow dev", "stop --size 1GiB dev", "start --publish 8080:80 dev",
                "create -f spec.json --volume data:/data", "create x --image a --publish 8080:80:1:2"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try parse(bad) }
    }
}

@Test func volumeSizesParseToMiB() {
    #expect(VolumeSize.parseMiB("8GiB") == 8192)
    #expect(VolumeSize.parseMiB("512mib") == 512)
    #expect(VolumeSize.parseMiB("128") == 128, "the storage minimum")
    #expect(VolumeSize.parseMiB("1024GiB") == 1 << 20, "1 TiB is the ceiling")
    #expect(VolumeSize.parseMiB("127MiB") == nil && VolumeSize.parseMiB("1025GiB") == nil
            && VolumeSize.parseMiB("0") == nil && VolumeSize.parseMiB("8GB") == nil
            && VolumeSize.parseMiB("-1MiB") == nil)
}

@Test func authorityFlagsRenderIntoTheSpecAndAreShown() throws {
    let command = try parse("create web --image nginx:stable --mode service --publish 8080:80 " +
                            "--publish 0.0.0.0:0:53/udp --publish [::1]:8443:443/tcp " +
                            "--volume data:/data --volume logs:/var/log:ro --mount /Users/me/src:/workspace " +
                            "--mount /tmp/out:/out:rw")
    let spec = try FlagSpec.make(command)
    let publish = try #require((spec["network"] as? [String: Any])?["publish"] as? [[String: Any]])
    #expect(publish.count == 3)
    #expect(publish[0]["hostAddress"] as? String == "127.0.0.1" && publish[0]["scope"] as? String == "loopback"
            && publish[0]["hostPort"] as? Int == 8080 && publish[0]["guestPort"] as? Int == 80
            && publish[0]["protocol"] as? String == "tcp")
    #expect(publish[1]["hostAddress"] as? String == "0.0.0.0" && publish[1]["scope"] as? String == "lan"
            && publish[1]["hostPort"] as? Int == 0 && publish[1]["protocol"] as? String == "udp")
    #expect(publish[2]["hostAddress"] as? String == "::1" && publish[2]["scope"] as? String == "loopback")
    let volumes = try #require(spec["volumes"] as? [[String: Any]])
    #expect(volumes[0]["readOnly"] as? Bool == false && volumes[1]["readOnly"] as? Bool == true
            && volumes[1]["destination"] as? String == "/var/log")
    let shares = try #require(spec["shares"] as? [[String: Any]])
    #expect(shares[0]["readOnly"] as? Bool == true && shares[1]["readOnly"] as? Bool == false)
    // The rendered spec validates against the real schema.
    let data = try JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])
    _ = try ConfigurationParser.validateVMSpec(data)
    #expect(FlagSpec.authorityLines(spec) == [
        "publish tcp 127.0.0.1:8080 -> 80 (loopback)",
        "publish udp 0.0.0.0:0 -> 53 (lan)",
        "publish tcp [::1]:8443 -> 443 (loopback)",
        "volume data -> /data (rw)",
        "volume logs -> /var/log (ro)",
        "mount /Users/me/src -> /workspace (ro)",
        "mount /tmp/out -> /out (rw)",
        "internet on",
    ])
    for bad in ["8080", "a:b", "8080:0", "70000:80", "8080:80/sctp", "[::1]8080:80"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try FlagSpec.publish(bad) }
    }
    for bad in ["data", "data:relative", "data:/d:rx", ":/d"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try FlagSpec.volume(bad) }
    }
    for bad in ["relative:/x", "/h:relative", "/h:/g:ro:extra"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try FlagSpec.mount(bad) }
    }
    #expect(FlagSpec.authorityLines(try FlagSpec.make(try parse("create x --image a"))) == ["internet on"])
}

// W09A2A: a serial ring's CR LF line ends render as lines, not as escapes.
@Test func serialLineEndsRenderAsLines() {
    let entry: [String: Any] = ["channel": "serial", "data": Data("[ 0.1] boot\r\n[ 0.2] ok\u{07}\r\nlast".utf8).base64EncodedString()]
    let (out, err) = LogRenderer.render(entry)
    #expect(out == "[ 0.1] boot\n[ 0.2] ok\\u{7}\nlast" && err.isEmpty)
}

@Test func anOmittedPublicationScopeIsShownAsLoopback() {
    let spec: [String: Any] = ["network": ["publish": [["protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0,
                                                        "guestPort": 80]]]]
    #expect(FlagSpec.authorityLines(spec) == ["publish tcp 127.0.0.1:0 -> 80 (loopback)", "internet on"])
}

// W14B: the plan says when --internet or --no-internet changed a template's choice.
@Test func theInternetLineSaysWhenAFlagChangedTheTemplate() {
    let grant: [String: Any] = ["kind": "broker", "name": "openai", "policy": "hermes-openai"]
    func spec(_ internet: Bool?) -> [String: Any] {
        guard let internet else { return [:] }
        return ["network": ["internet": internet, "allow": [grant], "publish": []]]
    }
    #expect(FlagSpec.authorityLines(spec(true), templateInternet: false)
            == ["internet on (--internet; the template has it off)", "broker openai -> policy hermes-openai"])
    #expect(FlagSpec.authorityLines(spec(false), templateInternet: true)
            == ["internet off (--no-internet; the template has it on)", "broker openai -> policy hermes-openai"])
    // The same as the template's, or not from a template: as before.
    #expect(FlagSpec.authorityLines(spec(true), templateInternet: true)
            == ["internet on", "broker openai -> policy hermes-openai"])
    #expect(FlagSpec.authorityLines(spec(false), templateInternet: false)
            == ["internet off", "broker openai -> policy hermes-openai"])
    #expect(FlagSpec.authorityLines(spec(false)) == ["internet off", "broker openai -> policy hermes-openai"])
    // No network is internet on.
    #expect(FlagSpec.authorityLines(spec(nil), templateInternet: true) == ["internet on"])
    #expect(FlagSpec.authorityLines(spec(nil), templateInternet: false)
            == ["internet on (--internet; the template has it off)"])
}
