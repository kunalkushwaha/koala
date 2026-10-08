import Foundation
import Testing

/// Every corpus input replays through its target on every test run: no trap,
/// and the same outcome twice. Inputs of open findings (fuzz/findings.json)
/// are skipped until their owning task fixes them.
@Test func corpusReplaysDeterministically() throws {
    let open = FuzzRepository.openFindings()
    for (name, target) in FuzzTargets.all.sorted(by: { $0.key < $1.key }) {
        let inputs = FuzzRepository.corpus(name)
        #expect(!inputs.isEmpty, "\(name) has seeds in fuzz/corpus")
        for input in inputs where !open.contains("\(name)/\(FuzzRepository.digest(input))") {
            #expect(outcome(target, input) == outcome(target, input),
                    "\(name) \(FuzzRepository.digest(input)) is deterministic")
        }
    }
}

/// A campaign for one target, on only when KOALA_FUZZ_TARGET is set
/// (scripts/test-s02a1.sh runs one process per target under ASan):
///   KOALA_FUZZ_INPUTS, KOALA_FUZZ_SECONDS  run until both are reached
///   KOALA_FUZZ_SEED                         the mutator seed
///   KOALA_FUZZ_OUT                          `current`, `summary.json` and `new/`
///   KOALA_FUZZ_DEADLINE, KOALA_FUZZ_RSS_MIB per-input deadline, RSS growth ceiling
///   KOALA_FUZZ_REPLAY                       run one input file and print its outcome
/// A trap, a hang or an exceeded ceiling ends the process or the test with
/// `FUZZ-FINDING`; the last input is in `current`.
@Test func campaign() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let name = environment["KOALA_FUZZ_TARGET"] else { return }
    let target = try #require(FuzzTargets.all[name] ?? FuzzTargets.selfTests[name], "unknown target \(name)")
    if let replay = environment["KOALA_FUZZ_REPLAY"] {  // reproduce one input: print its outcome
        let input = try Data(contentsOf: URL(fileURLWithPath: replay))
        let first = outcome(target, input), second = outcome(target, input)
        print("FUZZ-REPLAY \(name): " + first.prefix(300))
        if first != second { print("FUZZ-REPLAY nondeterministic:\n  \(first)\n  \(second)") }
        return
    }
    let out = URL(fileURLWithPath: try #require(environment["KOALA_FUZZ_OUT"]))
    let minimumInputs = Int(environment["KOALA_FUZZ_INPUTS"] ?? "") ?? 2_000
    let minimumSeconds = Double(environment["KOALA_FUZZ_SECONDS"] ?? "") ?? 0
    let deadline = Double(environment["KOALA_FUZZ_DEADLINE"] ?? "") ?? 5
    let rssCeiling = UInt64(Int(environment["KOALA_FUZZ_RSS_MIB"] ?? "") ?? 256) << 20
    let seed = UInt64(environment["KOALA_FUZZ_SEED"] ?? "") ?? 1
    try FileManager.default.createDirectory(at: out.appendingPathComponent("new"), withIntermediateDirectories: true)

    let open = FuzzRepository.openFindings()
    var seeds = FuzzRepository.corpus(name).filter { !open.contains("\(name)/\(FuzzRepository.digest($0))") }
    if seeds.isEmpty { seeds = [Data("seed".utf8)] }
    var mutator = Mutator(random: SplitMix64(seed: seed), maximumBytes: 1 << 20)
    let watchdog = Watchdog()
    let current = out.appendingPathComponent("current")
    var outcomes = Set(seeds.map { outcomeClass(outcome(target, $0)) })

    // Warm up with the seeds and 500 mutated inputs (allocator pools and the
    // ASan quarantine fill here), then take the baselines the oracles use.
    for input in seeds { _ = autoreleasepool { outcome(target, input) } }
    var warmup = Mutator(random: SplitMix64(seed: seed ^ 0x5741524D), maximumBytes: 1 << 20)
    for _ in 0..<500 {
        let input = warmup.mutate(seeds[Int(warmup.random.next() % UInt64(seeds.count))], other: seeds[0])
        try input.write(to: current)
        watchdog.arm(deadline, label: "\(name) warm-up")
        _ = autoreleasepool { outcome(target, input) }
        watchdog.disarm()
    }
    let baselineRSS = Oracles.residentBytes()
    let baselineFDs = Oracles.openDescriptors()
    let started = Date()
    var inputs = 0, kept = 0, slowest = 0.0, peakRSS = baselineRSS, finding: String?

    while inputs < minimumInputs || Date().timeIntervalSince(started) < minimumSeconds {
        let base = seeds[Int(mutator.random.next() % UInt64(seeds.count))]
        let other = seeds[Int(mutator.random.next() % UInt64(seeds.count))]
        let input = mutator.mutate(base, other: other)
        try input.write(to: current)
        watchdog.arm(deadline, label: "\(name) input \(inputs)")
        let begin = Date()
        // S02A3: one autorelease pool per call. Foundation's parsers return
        // autoreleased objects; this loop never returns to a run loop, so
        // without a pool they pile up and read as memory growth. Production
        // drains per task or dispatch block (measured in S02A3).
        let first = autoreleasepool { outcome(target, input) }
        let second = autoreleasepool { outcome(target, input) }
        slowest = max(slowest, Date().timeIntervalSince(begin) / 2)
        watchdog.disarm()
        inputs += 1
        if first != second { finding = "nondeterministic: \(first) then \(second)"; break }
        if outcomes.insert(outcomeClass(first)).inserted && kept < 200 {  // a new shape becomes a seed
            seeds.append(input); kept += 1
            try input.write(to: out.appendingPathComponent("new/\(FuzzRepository.digest(input))"))
        }
        if inputs % 250 == 0 {
            let rss = Oracles.residentBytes(); peakRSS = max(peakRSS, rss)
            if rss > baselineRSS + rssCeiling { finding = "memory: resident \(rss >> 20) MiB, baseline \(baselineRSS >> 20) MiB"; break }
            let fds = Oracles.openDescriptors()
            if fds > baselineFDs + 8 { finding = "descriptors: \(fds) open, baseline \(baselineFDs)"; break }
        }
    }
    let summary: [String: Any] = [
        "target": name, "seed": seed, "inputs": inputs,
        "seconds": Date().timeIntervalSince(started), "slowestInputSeconds": slowest,
        "baselineRSSMiB": baselineRSS >> 20, "peakRSSMiB": peakRSS >> 20,
        "descriptorDrift": Oracles.openDescriptors() - baselineFDs, "newSeeds": kept,
        "outcomeClasses": outcomes.count, "finding": finding as Any, "coverageGuided": false,
    ]
    try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]).write(to: out.appendingPathComponent("summary.json"))
    if let finding { Issue.record("FUZZ-FINDING \(name): \(finding)") }
}

/// Error type and case, or the first part of a success description: inputs
/// that reach a new class are kept as seeds.
private func outcomeClass(_ outcome: String) -> String {
    if outcome.hasPrefix("error:") { return String(outcome.prefix(80)) }
    return "ok:" + String(outcome.dropFirst(3).prefix(24)).filter { !$0.isNumber }
}
