import KoalaSystem
import Foundation
import KoalaCore
import KoalaImage

private func readAll(_ descriptor: Int32, maximum: Int) throws -> Data {
    var result = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let amount = read(descriptor, &buffer, buffer.count)
        if amount == 0 { return result }
        guard amount > 0 else { throw ImageError.filesystem("read extractor plan") }
        guard result.count + amount <= maximum else { throw ImageError.responseTooLarge }
        result.append(contentsOf: buffer[0..<amount])
    }
}

private func writeAll(_ data: Data, descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let amount = write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            guard amount > 0 else { throw ImageError.filesystem("write extractor result") }
            offset += amount
        }
    }
}

/// S04A2B1: the manager is this process's parent, and the only reader of its
/// result. If the manager dies, this process is re-parented and nothing will
/// read what it makes, so it ends instead of running on to its deadline
/// holding staging space (launchd doesn't kill it: the manager's job keeps
/// its process group, for the workers).
private func exitWhenOrphaned() {
    let parent = getppid()
    if parent == 1 { _exit(75) }
    Thread.detachNewThread {
        while true {
            if getppid() != parent { _exit(75) }
            usleep(100_000)
        }
    }
}

private struct Failure: Codable { let errorCode: String; let message: String }
private struct Envelope: Codable {
    let report: ExtractionReport?
    let failure: Failure?
}

@main struct Main {
    static func main() async {
        ignoreSigPipe()  // L01C4: Linux has no SO_NOSIGPIPE
        exitWhenOrphaned()
        do {
            guard CommandLine.arguments.count == 4,
                  ["inspect", "run"].contains(CommandLine.arguments[1]),
                  let planDescriptor = Int32(CommandLine.arguments[2]),
                  let resultDescriptor = Int32(CommandLine.arguments[3]),
                  planDescriptor >= 3, resultDescriptor >= 3 else {
                throw ImageError.extractionRejected(
                    "usage: koala-image-extractor inspect|run PLAN_FD RESULT_FD")
            }
#if os(Linux)
            // L04B2: confined, or nothing is read: the plan and the layers
            // are untrusted input. "/" is never in the extractor's profile.
            do { try verifyConfined(probe: "/") } catch {
                throw ImageError.extractionRejected("koala-image-extractor is not confined: \(error)")
            }
            // L09D: no core of the layers it reads (or the manager's
            // RLIMIT_CORE and coredump_filter, inherited).
            do { try CoreDumps.off(.none, inherited: true) } catch {
                throw ImageError.extractionRejected("koala-image-extractor: \(error)")
            }
#endif
            let plan = try JSONDecoder().decode(
                ExtractionPlan.self, from: readAll(planDescriptor, maximum: 1024 * 1024))
            let inspecting = CommandLine.arguments[1] == "inspect"
            if inspecting { FaultPoints.hit("extractor.inspect-started") } else { FaultPoints.hit("extractor.build-started") }
            let report = inspecting
                ? try await LayerExtractor.inspect(plan)
                : try await LayerExtractor.build(plan)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try writeAll(
                try encoder.encode(Envelope(report: report, failure: nil)),
                descriptor: resultDescriptor)
            if !inspecting { FaultPoints.hit("extractor.result-written") }
        } catch {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let failure = Envelope(
                report: nil,
                failure: Failure(
                    errorCode: ImageControlRoutes.errorCode(error), message: String(describing: error)))
            if CommandLine.arguments.count >= 4,
               let resultDescriptor = Int32(CommandLine.arguments[3]),
               let data = try? encoder.encode(failure) {
                try? writeAll(data, descriptor: resultDescriptor)
            }
            exit(1)
        }
    }
}
