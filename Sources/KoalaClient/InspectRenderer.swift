import Foundation
import KoalaSystem

/// W12: the human views of `inspect`, `stats`, `execution inspect`, `secret
/// inspect`, `credential inspect`, `system info` and `policy inspect`: a
/// title, then aligned labels and values. Every value is escaped; `--json`
/// is the machine form.
public enum InspectRenderer {
    public typealias Entry = (label: String, lines: [String])

    /// Labels are at most 10 characters (a longer one keeps a space after it,
    /// out of line, rather than being cut); an empty entry reads "none".
    public static func labeled(title: String, _ entries: [Entry]) -> [String] {
        var out = [TerminalText.escape(title)]
        for entry in entries {
            for (index, line) in (entry.lines.isEmpty ? ["none"] : entry.lines).enumerated() {
                let label = index == 0 ? entry.label : ""
                out.append("  " + label.padding(toLength: max(11, label.count + 1), withPad: " ", startingAt: 0)
                           + TerminalText.escape(line))
            }
        }
        return out
    }

    // MARK: koala inspect VM

    public static func vm(_ vm: [String: Any], zone: TimeZone = .current) -> [String] {
        let spec = vm["spec"] as? [String: Any] ?? [:]
        var entries: [Entry] = []
        var state = text(vm["observedState"]) ?? "-"
        if state == "Failed", let failure = vm["lastFailure"] as? [String: Any] {
            state += ": " + (text(failure["code"]) ?? "unknown")
            if let reason = text(failure["reason"]) { state += " (\(reason))" }
            if let at = time(failure["at"], zone: zone) { state += " at \(at)" }
        }
        // C32: the run ID is on the `run` line alone.
        entries.append(("state", [state]))
        entries.append(("mode", ["\(text(spec["mode"]) ?? text(vm["mode"]) ?? "-"), \(text(spec["profile"]) ?? "default") profile"]))
        if let image = spec["image"] as? [String: Any] {
            var lines = [(text(image["kind"]) == "catalog" ? "catalog " : "") + (text(image["reference"]) ?? "-")]
            if let digest = text(image["digest"]) {
                let platform = (text(image["platform"]) ?? "").split(separator: "/").last.map(String.init) ?? ""
                lines.append("\(platform.isEmpty ? "" : platform + " ")digest \(short(digest))")
            }
            entries.append(("image", lines))
        }
        if let resources = spec["resources"] as? [String: Any] {
            let cpus = int(resources["vcpus"]) ?? 0
            entries.append(("resources", ["\(cpus) vCPU\(cpus == 1 ? "" : "s"), "
                                          + "\(size(miB: int(resources["memoryMiB"]) ?? 0)) memory, "
                                          + "\(size(miB: int(resources["diskMiB"]) ?? 0)) disk"]))
        }
        let process = spec["process"] as? [String: Any] ?? [:]
        let entrypoint = process["entrypoint"] as? [String], arguments = process["arguments"] as? [String]
        switch (entrypoint, arguments) {
        case (nil, nil): entries.append(("command", ["the image's"]))
        case (nil, let arguments?): entries.append(("command", ["the image's entrypoint, with: " + quote(arguments)]))
        case (let entrypoint?, let arguments): entries.append(("command", [quote(entrypoint + (arguments ?? []))]))
        }
        entries.append(("user", [text(process["user"]) ?? "the image's"]))
        if let directory = text(process["workingDirectory"]) { entries.append(("workdir", [directory])) }
        if let seconds = int(process["timeoutSeconds"]) { entries.append(("timeout", ["\(seconds) s"])) }
        if let environment = process["environment"] as? [String: Any], !environment.isEmpty {
            entries.append(("env", environment.keys.sorted().map { "\($0)=\(text(environment[$0]) ?? "")" }))
        }
        let network = spec["network"] as? [String: Any] ?? [:]
        entries.append(("internet", [(network["internet"] as? Bool) == false ? "off" : "on"]))
        entries.append(("grants", (network["allow"] as? [[String: Any]] ?? []).map(grant)))
        let live = vm["network"] as? [String: Any] ?? [:]
        if let error = live["policyError"] as? [String: Any] {
            entries.append(("network", ["refused: \(text(error["pointer"]) ?? "-"): \(text(error["reason"]) ?? "-")"]))
        }
        let aliases = (live["aliases"] as? [[String: Any]] ?? []).map {
            "\(text($0["name"]) ?? "-") -> \(text($0["finalAddress"]) ?? "-")"
        }
        if !aliases.isEmpty { entries.append(("names", aliases)) }
        if live["attached"] as? Bool == true {
            entries.append(("published", (live["published"] as? [[String: Any]] ?? []).map { listener($0) }))
        } else {
            entries.append(("published", (network["publish"] as? [[String: Any]] ?? []).map { listener($0) + ", not listening" }))
        }
        entries.append(("volumes", (spec["volumes"] as? [[String: Any]] ?? []).map {
            "\(text($0["name"]) ?? "-") at \(text($0["destination"]) ?? "-"), \(access($0["readOnly"]))"
        }))
        entries.append(("shares", (spec["shares"] as? [[String: Any]] ?? []).map {
            "\(text($0["source"]) ?? "-") at \(text($0["destination"]) ?? "-"), \(access($0["readOnly"]))"
        }))
        entries.append(("secrets", (spec["secrets"] as? [[String: Any]] ?? []).map { secret in
            let name = text(secret["name"]) ?? "-"
            if let variable = text(secret["variable"]) { return "\(name) as $\(variable)" }
            return "\(name) as the file \(text(secret["destination"]) ?? "-")"
        }))
        // W14: a VM made from a template says which, in its labels.
        if let labels = spec["labels"] as? [String: Any], !labels.isEmpty {
            entries.append(("labels", labels.keys.sorted().map { "\($0)=\(text(labels[$0]) ?? "")" }))
        }
        var run: [String] = []
        if let id = text(vm["currentRunId"]) { run.append(id) }
        if let execution = text(vm["primaryExecutionId"]) { run.append("primary execution \(execution)") }
        entries.append(("run", run))
        entries.append(("spec", ["generation \(text(vm["specGeneration"]) ?? "-"); cleanup: \(text(vm["cleanupPolicy"]) ?? "-")"]))
        return labeled(title: "\(text(vm["name"]) ?? "-") (\(text(vm["id"]) ?? "-"))", entries)
    }

    static func grant(_ grant: [String: Any]) -> String {
        let kind = text(grant["kind"]) ?? "-"
        let ports = (grant["ports"] as? [Any] ?? []).compactMap(text).joined(separator: ",")
        let protocolName = text(grant["protocol"]) ?? "tcp"
        switch kind {
        case "broker":
            let name = text(grant["name"]) ?? "-"
            let limitObject = grant["limits"] as? [String: Any] ?? [:]
            let limits = limitObject.keys.sorted().map { "\($0) \(text(limitObject[$0]) ?? "-")" }
            return "broker \(name) -> policy \(text(grant["policy"]) ?? "-") (\(name).broker.koala.internal)"
                + (limits.isEmpty ? "" : ", limits: " + limits.joined(separator: ", "))
        case "host-service": return "host-service \(text(grant["address"]) ?? "-"):\(ports)/\(protocolName)"
        case "lan": return "lan \(text(grant["cidr"]) ?? "-"):\(ports)/\(protocolName)"
        case "domain": return "domain \(text(grant["name"]) ?? "-"):\(ports)/tcp"
        default: return kind
        }
    }

    static func listener(_ entry: [String: Any]) -> String {
        let address = text(entry["hostAddress"]) ?? "127.0.0.1"
        let host = address.contains(":") ? "[\(address)]" : address
        return "\(host):\(text(entry["hostPort"]) ?? "-") -> \(text(entry["guestPort"]) ?? "-")/\(text(entry["protocol"]) ?? "tcp")"
            + " (\(text(entry["scope"]) ?? "loopback"))"
    }

    // MARK: koala stats VM

    /// W17: `previous` is an earlier sample of the same VM; with it the
    /// guest's CPU reads as a percentage too.
    public static func stats(_ view: [String: Any], previous: [String: Any]? = nil, zone: TimeZone = .current) -> [String] {
        var entries: [Entry] = []
        var state = text(view["observedState"]) ?? "-"
        if let run = text(view["currentRunId"]) { state += ", run \(run)" }
        entries.append(("state", [state]))
        let source = text(view["provenance"]) == "manager-reservations" ? "reserved by the manager"
            : "source: \(text(view["provenance"]) ?? "-")"
        if let host = view["host"] as? [String: Any] {
            if let started = time(host["startedAt"], zone: zone) { entries.append(("started", [started])) }
            entries.append(("memory", ["\(bytes(int64(host["guestMemoryBytes"]))) for the guest, plus "
                                       + "\(bytes(int64(host["hostOverheadBytes"]))) host overhead, \(source)"]))
            entries.append(("disk", ["\(bytes(int64(host["diskGrowthBytes"]))) for growth, \(source)"]))
        } else {
            entries.append(("memory", ["none (no live run)"]))
        }
        entries += StatsRenderer.usageEntries(previous: previous, current: view)
        if let sampled = time(view["sampledAt"], zone: zone) { entries.append(("sampled", [sampled])) }
        return labeled(title: "\(text(view["name"]) ?? "-") (\(text(view["vmId"]) ?? "-"))", entries)
    }

    // MARK: koala execution inspect

    public static func execution(_ view: [String: Any], zone: TimeZone = .current) -> [String] {
        var entries: [Entry] = []
        let state = text(view["state"]) ?? "-"
        var described = state
        if let code = int(view["exitCode"]) { described = "exited with code \(code)" }
        else if let signal = int(view["signal"]) { described = "killed by signal \(signal)" }
        else if let reason = text(view["reason"]) { described = "\(state.lowercased()): \(reason)" }
        else { described = state.lowercased() }
        entries.append(("state", [described]))
        entries.append(("vm", ["\(text(view["vmId"]) ?? "-"), run \(text(view["runId"]) ?? "-")"]))
        entries.append(("kind", [text(view["kind"]) ?? "-"]))
        if let started = time(view["startedAt"], zone: zone) { entries.append(("started", [started])) }
        if let finished = time(view["finishedAt"], zone: zone) {
            let seconds = date(view["finishedAt"]).flatMap { end in date(view["startedAt"]).map { end.timeIntervalSince($0) } }
            entries.append(("finished", [finished + (seconds.map { String(format: " (after %.1f s)", $0) } ?? "")]))
        }
        if let deadline = time(view["deadlineAt"], zone: zone) { entries.append(("deadline", [deadline])) }
        entries.append(("logs", [view["logsTruncated"] as? Bool == true ? "truncated" : "complete"]))
        return labeled(title: "execution \(text(view["executionId"]) ?? "-")", entries)
    }

    // MARK: secrets, credentials, system info

    public static func secret(_ metadata: [String: Any], zone: TimeZone = .current) -> [String] {
        var entries: [Entry] = [("value", ["\(bytes(int64(metadata["byteCount"]))), never shown"]),
                                ("version", [text(metadata["version"]) ?? "-"])]
        if let updated = time(metadata["updatedAt"], zone: zone) { entries.append(("updated", [updated])) }
        return labeled(title: text(metadata["name"]) ?? "-", entries)
    }

    public static func credential(_ reply: [String: Any]) -> [String] {
        labeled(title: text(reply["name"]) ?? "-", [("stored", [reply["exists"] as? Bool == true
            ? "yes, \(credentialPlace); never shown" : "no"])])
    }

    /// Where the broker keeps its credentials on this host (L06D3a).
    #if canImport(Darwin)
    static let credentialPlace = "in your login keychain for the broker"
    #else
    static let credentialPlace = "in the broker's encrypted credential files"
    #endif

    /// L06F1: `koala system check`: the checks as a table, then each
    /// failure's fix (one per check, wrapped under its label), then the verdict.
    public static func readiness(_ report: [String: Any]) -> [String] {
        let checks = report["checks"] as? [[String: Any]] ?? []
        var out = TemplateListing.table(["CHECK", "RESULT", "DETAIL"], checks.map {
            [text($0["name"]) ?? "-", text($0["result"]) ?? "-", text($0["detail"]) ?? "-"]
        }, wrapLast: true)
        let failures = checks.filter { text($0["result"]) == "fail" }
        if !failures.isEmpty {
            out.append("")
            let width = failures.map { (text($0["name"]) ?? "").count }.max() ?? 0
            for failure in failures {
                let label = "Fix " + (text(failure["name"]) ?? "-") + ":"
                let lead = label.padding(toLength: width + 6, withPad: " ", startingAt: 0)
                let lines = TemplateListing.wrap(TerminalText.escape(text(failure["fix"]) ?? "-"), TemplateListing.width - lead.count)
                out.append(TerminalText.escape(lead) + lines[0])
                out += lines.dropFirst().map { String(repeating: " ", count: lead.count) + $0 }
            }
        }
        out.append("")
        out.append(failures.isEmpty ? "Ready."
                   : "Not ready: \(failures.count) check\(failures.count == 1 ? "" : "s") failed.")
        return out
    }

    public static func systemInfo(_ report: [String: Any]) -> [String] {
        let installation = report["installation"] as? [String: Any] ?? [:]
        let manager = report["manager"] as? [String: Any]
        let status = report["status"] as? [String: Any]
        var rows: [Entry] = []
        // W18: the CLI's release, and the manager's when it differs.
        if let cli = text((report["cli"] as? [String: Any])?["version"]) {
            let running = text(status?["version"]) ?? text(manager?["version"])
            var line = cli
            if let running, running != cli {
                // A restart helps only between releases, not with a development build.
                line += cli == "dev" || running == "dev" ? " (manager \(running))"
                    : " (manager \(running): restart it to use the new version)"
            }
            rows.append(("version", [line]))
        }
        rows += [
            ("install", [installation["verified"] as? Bool == true
                ? "verified, \(text(installation["executable"]) ?? "-")"
                : "unverified (\(text(installation["reason"]) ?? "-"))"]),
            ("manager", [manager.map { "running, build \(text($0["serverBuild"]) ?? "-")" } ?? "not reachable"]),
        ]
        // W08D1: how long `koala events` keeps audit events.
        if let hours = int((manager?["retention"] as? [String: Any])?["auditHours"]), hours > 0 {
            rows.append(("events", ["kept \(duration(hours: hours))"]))
        }
        // A null status (not an absent one) is an older manager's 404.
        if manager != nil, let value = report["status"] {
            if let status = value as? [String: Any] { rows += systemStatus(status) }
            else { rows.append(("capacity", ["not available from this manager"])) }
        }
        return labeled(title: "koala", rows)
    }

    /// W18: the audit copy, then what a new VM would get, in the terms
    /// admission decides by, so a refusal can be understood and fixed.
    static func systemStatus(_ status: [String: Any]) -> [Entry] {
        var rows: [Entry] = []
        if let copy = status["auditCopy"] as? [String: Any] {
            let behind = int64(copy["behind"])
            var line = (text(copy["destination"]) ?? "-")
                + (behind == 0 ? ", up to date" : ", \(behind) \(behind == 1 ? "event" : "events") waiting")
            if let dropped = int(copy["droppedLines"]) {
                line += dropped == 0 ? "; none dropped" : "; \(dropped) \(dropped == 1 ? "line" : "lines") dropped"
            } else {
                line += "; drops aren't reported by macOS"
            }
            rows.append(("audit copy", [line]))
        }
        guard let admission = status["admission"] as? [String: Any] else { return rows }
        guard admission["available"] as? Bool == true else {
            rows.append(("new VMs", ["unknown: \(text(admission["reason"]) ?? "-")"]))
            return rows
        }
        let running = int(admission["runningVMs"]) ?? 0
        let reason = text(admission["reason"]) ?? "-"
        if admission["acceptingNewVMs"] as? Bool == true {
            rows.append(("new VMs", ["accepted (\(running) running)"]))
        } else {
            let fix = reason.contains("disk")
                ? "free disk space, or remove images (koala image prune) or VMs (koala rm VM)"
                : "close other apps, or stop a VM you don't need (koala stop VM)"
            // Under the 13-column label, within 100 columns.
            rows.append(("new VMs", TemplateListing.wrap("refused: \(reason)", 87)
                                    + TemplateListing.wrap("to fix: \(fix)", 87)))
        }
        let memory = admission["memory"] as? [String: Any] ?? [:]
        var memoryLines = [
            "\(bytes(int64(memory["availableBytes"]))) free for new VMs: \(bytes(int64(memory["physicalBytes"]))), "
                + "less \(bytes(int64(memory["hostReserveBytes"]))) kept for the system",
            "and \(bytes(int64(memory["reservedBytes"]))) reserved by running VMs",
            "a new VM needs its memory plus \(bytes(int64(memory["leanOverheadBytes"]))) (lean) "
                + "or \(bytes(int64(memory["fullOverheadBytes"]))) (full)",
        ]
        if let pressure = text(memory["pressure"]), pressure != "normal" {
            memoryLines.append("\(text(memory["pressureSource"]) ?? "memory pressure") is \(pressure)")
        }
        rows.append(("memory", memoryLines))
        let disk = admission["disk"] as? [String: Any] ?? [:]
        rows.append(("disk", [
            "\(bytes(int64(disk["availableBytes"]))) free for new VMs: \(bytes(int64(disk["freeBytes"]))) free, "
                + "less \(bytes(int64(disk["hostReserveBytes"]))) kept free",
            "and \(bytes(int64(disk["promisedBytes"]))) promised to running VMs",
        ]))
        return rows
    }

    /// Whole days when the hours divide evenly, else hours.
    static func duration(hours: Int) -> String {
        if hours % 24 == 0 { return hours == 24 ? "1 day" : "\(hours / 24) days" }
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }

    // MARK: Formatting

    static func text(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, isBooleanNumber(number) { return number.boolValue ? "true" : "false" }
        return "\(value)"
    }

    static func int(_ value: Any?) -> Int? { (value as? NSNumber).flatMap { isBooleanNumber($0) ? nil : $0.intValue } }
    static func int64(_ value: Any?) -> Int64 { (value as? NSNumber)?.int64Value ?? 0 }

    static func access(_ readOnly: Any?) -> String { (readOnly as? Bool) == false ? "read-write" : "read-only" }

    /// `sha256:` and the first 12 hex digits.
    static func short(_ digest: String) -> String {
        guard digest.hasPrefix("sha256:"), digest.count > 19 else { return digest }
        return String(digest.prefix(19)) + "…"
    }

    public static func size(miB: Int) -> String { miB > 0 && miB % 1024 == 0 ? "\(miB / 1024) GiB" : "\(miB) MiB" }

    public static func bytes(_ count: Int64) -> String {
        let kib: Int64 = 1024, mib = kib * 1024, gib = mib * 1024
        switch count {
        case ..<kib: return count == 1 ? "1 byte" : "\(count) bytes"
        case ..<mib: return count % kib == 0 ? "\(count / kib) KiB" : String(format: "%.1f KiB", Double(count) / Double(kib))
        case ..<gib: return count % mib == 0 ? "\(count / mib) MiB" : String(format: "%.1f MiB", Double(count) / Double(mib))
        default: return count % gib == 0 ? "\(count / gib) GiB" : String(format: "%.1f GiB", Double(count) / Double(gib))
        }
    }

    static func date(_ value: Any?) -> Date? {
        guard let string = text(value) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    /// Local time with the zone's abbreviation; an unparseable value as is.
    static func time(_ value: Any?, zone: TimeZone) -> String? {
        guard let string = text(value) else { return nil }
        guard let date = date(value) else { return string }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date) + " " + (zoneAbbreviation(zone, at: date) ?? zone.identifier)
    }

    /// Shell-style quoting, so arguments with spaces stay distinguishable.
    static func quote(_ words: [String]) -> String {
        words.map { word in
            let plain = !word.isEmpty && word.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || "._/:=@%+,-".unicodeScalars.contains($0)
            }
            return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
