// W17: `koala stats` text. The API returns cumulative counters; a rate (CPU
// %) needs the previous sample of the same run, so every function takes it.
import Foundation
import KoalaSystem

public enum StatsRenderer {
    public static let footnote = "CPU %, MEMORY and PIDS are reported by each guest (not verified); "
        + "DISK and NET I/O by the host."

    /// `koala stats`: one row per running VM (`GET /v1/stats`).
    public static func table(previous: [String: Any]?, current: [String: Any]) -> [String] {
        let views = current["vms"] as? [[String: Any]] ?? []
        guard !views.isEmpty else { return ["No running VMs."] }
        let before = Dictionary(
            (previous?["vms"] as? [[String: Any]] ?? []).compactMap { view in
                InspectRenderer.text(view["vmId"]).map { ($0, view) }
            }, uniquingKeysWith: { first, _ in first })
        let rows = views.map { view -> [String] in
            let guest = Guest(view)
            let usage = view["usage"] as? [String: Any]
            let memory = guest.memoryBytes.map { used -> String in
                let host = view["host"] as? [String: Any]
                let total = InspectRenderer.int64(host?["guestMemoryBytes"])
                return InspectRenderer.bytes(used) + (total > 0 ? " / " + InspectRenderer.bytes(total) : "")
            }
            let writable = (usage?["disks"] as? [[String: Any]] ?? []).first { InspectRenderer.text($0["role"]) == "writable" }
            return [
                name(InspectRenderer.text(view["name"]) ?? "-"),
                cpuPercent(previous: InspectRenderer.text(view["vmId"]).flatMap { before[$0] }, current: view)
                    .map { String(format: "%.1f%%", $0) } ?? "-",
                memory ?? "-",
                guest.processes.map(String.init) ?? "-",
                writable.map { InspectRenderer.bytes(InspectRenderer.int64($0["allocatedBytes"])) } ?? "-",
                Network(usage).bytes.map { "\(InspectRenderer.bytes($0.received)) / \(InspectRenderer.bytes($0.sent))" } ?? "-",
            ]
        }
        return TemplateListing.table(["NAME", "CPU %", "MEMORY", "PIDS", "DISK", "NET I/O"], rows) + [footnote]
    }

    /// `koala stats VM`'s lines after the reservations: disks, network,
    /// Koala's processes and the guest's own figures.
    static func usageEntries(previous: [String: Any]?, current view: [String: Any]) -> [InspectRenderer.Entry] {
        var entries: [InspectRenderer.Entry] = []
        if let usage = view["usage"] as? [String: Any] {
            let disks = usage["disks"] as? [[String: Any]] ?? []
            for disk in disks where InspectRenderer.text(disk["role"]) == "writable" {
                entries.append(("disk used", ["\(allocated(disk)) (writable; shares blocks with the image)"]))
            }
            let volumes = disks.filter { InspectRenderer.text($0["role"]) == "volume" }
            if !volumes.isEmpty {
                entries.append(("volumes", volumes.map { "\(InspectRenderer.text($0["name"]) ?? "-"): \(allocated($0))" }))
            }
            entries.append(("network", [Network(usage).line]))
            entries.append(("koala", processes(usage["processes"] as? [String: Any] ?? [:])))
            // L12A: the VM's own processes, measured on Linux (no section on macOS).
            if let vm = usage["vm"] as? [String: Any] {
                entries.append(("vm", vmLines(vm, percent: vmCPUPercent(previous: previous, current: view))))
            }
        }
        let guest = Guest(view)
        if guest.available {
            var figures: [String] = []
            if let memory = guest.memoryBytes { figures.append("\(InspectRenderer.bytes(memory)) memory") }
            if let cpu = guest.cpuMicroseconds {
                let percent = cpuPercent(previous: previous, current: view).map { String(format: " (%.1f%%)", $0) } ?? ""
                figures.append(String(format: "%.1f s CPU", Double(cpu) / 1_000_000) + percent)
            }
            if let processes = guest.processes { figures.append(processes == 1 ? "1 process" : "\(processes) processes") }
            entries.append(("guest", [figures.joined(separator: ", "), "reported by the guest, not verified"]))
        } else {
            entries.append(("guest", ["no figures from inside the guest (\(guest.reason ?? "-"))"]))
        }
        return entries
    }

    /// The guest's CPU use between two samples of the same run, in percent
    /// of one CPU (several busy CPUs read above 100%).
    static func cpuPercent(previous: [String: Any]?, current: [String: Any]) -> Double? {
        guard let previous,
              let run = InspectRenderer.text(current["currentRunId"]),
              InspectRenderer.text(previous["currentRunId"]) == run,
              let now = Guest(current).cpuMicroseconds, let then = Guest(previous).cpuMicroseconds, now >= then,
              let end = InspectRenderer.date(Guest(current).sampledAt ?? current["sampledAt"]),
              let start = InspectRenderer.date(Guest(previous).sampledAt ?? previous["sampledAt"]) else { return nil }
        let seconds = end.timeIntervalSince(start)
        guard seconds >= 0.1 else { return nil }
        return Double(now - then) / 1_000_000 / seconds * 100
    }

    static func name(_ text: String) -> String { text.count > 24 ? String(text.prefix(23)) + "…" : text }

    static func allocated(_ disk: [String: Any]) -> String {
        "\(InspectRenderer.bytes(InspectRenderer.int64(disk["allocatedBytes"]))) allocated of "
            + InspectRenderer.bytes(InspectRenderer.int64(disk["logicalBytes"]))
    }

    static func processes(_ object: [String: Any]) -> [String] {
        guard object["available"] as? Bool == true else {
            return ["not measured (\(InspectRenderer.text(object["reason"]) ?? "-"))"]
        }
        let roles = Set((object["members"] as? [[String: Any]] ?? []).compactMap { InspectRenderer.text($0["role"]) })
        // L12A: on Linux the run's network device is a koala-net too.
        let net = !roles.isDisjoint(with: ["network-helper", "network-device"])
        let who = !roles.contains("worker") ? "koala-net" : net ? "the worker and koala-net" : "the worker"
        let cpu = Double(InspectRenderer.int64(object["cpuNanoseconds"])) / 1_000_000_000
        return ["\(InspectRenderer.bytes(InspectRenderer.int64(object["footprintBytes"]))) memory, "
                + String(format: "%.1f s CPU", cpu) + ", used by \(who)",
                "(the VM's own memory and CPU are not included)"]
    }

    /// L12A: the VM's own memory and CPU, as the host measures them.
    static func vmLines(_ object: [String: Any], percent: Double?) -> [String] {
        guard object["available"] as? Bool == true else {
            return ["not measured (\(InspectRenderer.text(object["reason"]) ?? "-"))"]
        }
        let cpu = Double(InspectRenderer.int64(object["cpuNanoseconds"])) / 1_000_000_000
        let roles = (object["members"] as? [[String: Any]] ?? []).compactMap { InspectRenderer.text($0["role"]) }
        let names = roles.map { role -> String in
            switch role {
            case "hypervisor": "Cloud Hypervisor"
            case "file-share": "virtiofsd"
            default: "other processes"
            }
        }
        let who = names.count < 2 ? names.joined()
            : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return ["\(InspectRenderer.bytes(InspectRenderer.int64(object["memoryBytes"]))) memory, "
                + String(format: "%.1f s CPU", cpu) + (percent.map { String(format: " (%.1f%%)", $0) } ?? ""),
                (who.isEmpty ? "" : who + ", ") + "measured by the host"]
    }

    /// The VM's own CPU use between two samples of the same run, in percent of
    /// one CPU.
    static func vmCPUPercent(previous: [String: Any]?, current: [String: Any]) -> Double? {
        func cpu(_ view: [String: Any]) -> Int64? {
            guard let vm = (view["usage"] as? [String: Any])?["vm"] as? [String: Any],
                  vm["available"] as? Bool == true, let value = vm["cpuNanoseconds"] as? NSNumber,
                  !isBooleanNumber(value) else { return nil }
            return value.int64Value
        }
        guard let previous, let run = InspectRenderer.text(current["currentRunId"]),
              InspectRenderer.text(previous["currentRunId"]) == run,
              let now = cpu(current), let then = cpu(previous), now >= then,
              let end = InspectRenderer.date(current["sampledAt"]),
              let start = InspectRenderer.date(previous["sampledAt"]) else { return nil }
        let seconds = end.timeIntervalSince(start)
        guard seconds >= 0.1 else { return nil }
        return Double(now - then) / 1_000_000_000 / seconds * 100
    }

    struct Guest {
        let available: Bool
        let reason: String?
        let memoryBytes: Int64?
        let cpuMicroseconds: Int64?
        let processes: Int64?
        let sampledAt: Any?

        init(_ view: [String: Any]) {
            let guest = view["guest"] as? [String: Any] ?? [:]
            let available = guest["available"] as? Bool == true
            self.available = available
            reason = InspectRenderer.text(guest["reason"])
            let number = { (key: String) -> Int64? in
                guard available, let value = guest[key] as? NSNumber, !isBooleanNumber(value) else { return nil }
                return value.int64Value
            }
            memoryBytes = number("memoryBytes"); cpuMicroseconds = number("cpuMicroseconds")
            processes = number("processes"); sampledAt = guest["sampledAt"]
        }
    }

    struct Network {
        let object: [String: Any]?
        init(_ usage: [String: Any]?) { object = usage?["network"] as? [String: Any] }

        /// What the guest received and sent (W17C), once koala-net counted it.
        var bytes: (received: Int64, sent: Int64)? {
            guard let object, object["available"] as? Bool == true,
                  object["guestReceivedBytes"] is NSNumber, object["guestSentBytes"] is NSNumber else { return nil }
            return (InspectRenderer.int64(object["guestReceivedBytes"]), InspectRenderer.int64(object["guestSentBytes"]))
        }

        var line: String {
            guard let object, object["available"] as? Bool == true else {
                return "not measured (\(InspectRenderer.text(object?["reason"]) ?? "-"))"
            }
            let opened = InspectRenderer.int64(object["openedFlows"])
            let open = InspectRenderer.int64(object["activeFlows"])
            let denied = InspectRenderer.int64(object["deniedFlows"])
            let flows = "\(opened) \(opened == 1 ? "connection" : "connections") (\(open) open), \(denied) blocked"
            guard let bytes else { return flows }
            return "\(InspectRenderer.bytes(bytes.received)) received, \(InspectRenderer.bytes(bytes.sent)) sent; " + flows
        }
    }
}
