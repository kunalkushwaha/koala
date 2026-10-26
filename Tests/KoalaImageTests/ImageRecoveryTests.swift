import Foundation
import Testing
import KoalaAPI
import KoalaCore
@_spi(Testing) @testable import KoalaImage

// S04A2B1: the image path after a helper or manager crash.

private func scratch(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-s04a2b1-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// A stand-in extractor: BODY runs as `bash` with `inspect PLAN_FD RESULT_FD`,
/// so `$3` is the result descriptor. (L01B2: bash, not sh: Linux's sh is
/// dash, which cannot redirect to a descriptor above 9; macOS's sh is bash.)
private func helper(_ root: URL, _ body: String) throws -> ExtractorClient {
    let executable = root.appendingPathComponent("helper-\(UUID().uuidString.lowercased())")
    try Data("#!/bin/bash\n\(body)\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    // Bash scripts stand in for the extractor: unconfined (L04B2).
    return ExtractorClient(executable: executable, workingDirectory: root.appendingPathComponent("channels"),
                           confined: false)
}

private let plan = ExtractionPlan(
    layers: [], outputBytes: 128 * 1024 * 1024, limits: ExtractionLimits(timeoutSeconds: 30))
private let report = #"{"report":{"entries":0,"expandedBytes":0,"layerDiffIDs":[],"xattrBytes":0}}"#

private func writes(_ envelope: String, exit status: Int) -> String {
    "printf '%s' '\(envelope)' >&\"$3\"; exit \(status)"
}

@Test func aHelperThatEndsWithoutADecisionFailsThePreparationNotTheImage() async throws {
    let root = try scratch("outcome")
    defer { try? FileManager.default.removeItem(at: root) }
    let cases: [(String, ImageError)] = [
        ("kill -9 $$", .extractorFailed("signal 9")),
        ("exit 86", .extractorFailed("exit status 86")),
        (writes(report, exit: 3), .extractorFailed("exit status 3")),
        ("exit 0", .extractorFailed("no result")),
        (writes(#"{"failure":{"errorCode":"INTERNAL","message":"disk full"}}"#, exit: 1),
         .extractorFailed("disk full")),
    ]
    for (body, expected) in cases {
        let client = try helper(root, body)
        await #expect(throws: expected) {
            try await client.run(plan: plan, descriptors: [], inspectOnly: true)
        }
        #expect(ImageControlRoutes.errorCode(expected) == "IMAGE_PREPARATION_FAILED")
    }
    // The helper's own text reaches the user's reason, bounded.
    let long = try helper(root, writes(
        #"{"failure":{"errorCode":"INTERNAL","message":"\#(String(repeating: "x", count: 5000))"}}"#, exit: 1))
    await #expect(throws: ImageError.extractorFailed(String(repeating: "x", count: 200))) {
        try await long.run(plan: plan, descriptors: [], inspectOnly: true)
    }
    let reason = try #require(ImageControlRoutes.failure(ImageError.extractorFailed("signal 9")))
    #expect(try JSONDecoder().decode([String: String].self, from: reason)
        == ["reason": "the image helper failed (signal 9); run the command again"])
}

@Test func theHelpersOwnDecisionsKeepTheirMeaning() async throws {
    let root = try scratch("decided")
    defer { try? FileManager.default.removeItem(at: root) }
    let rejected = try helper(root, writes(
        #"{"failure":{"errorCode":"IMAGE_INCOMPATIBLE","message":"bad layer"}}"#, exit: 1))
    await #expect(throws: ImageError.extractionRejected("bad layer")) {
        try await rejected.run(plan: plan, descriptors: [], inspectOnly: true)
    }
    let exhausted = try helper(root, writes(
        #"{"failure":{"errorCode":"RESOURCE_EXHAUSTED","message":"too big"}}"#, exit: 1))
    await #expect(throws: ImageError.expansionLimit) {
        try await exhausted.run(plan: plan, descriptors: [], inspectOnly: true)
    }
    let succeeded = try helper(root, writes(report, exit: 0))
    let value = try await succeeded.run(plan: plan, descriptors: [], inspectOnly: true)
    #expect(value == ExtractionReport(
        expandedBytes: 0, entries: 0, xattrBytes: 0, layerDiffIDs: [], users: nil))
    #expect(ImageControlRoutes.failure(ImageError.extractionRejected("bad layer")) == nil)
}

@Test func imageOperationsACrashInterruptedFailWithAReason() async throws {
    let root = try scratch("operations")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let operations = OperationService(store: state)
    func request(_ key: String) -> APIRequest {
        APIRequest(method: "POST", path: "/v1/images/pull",
                   headers: ["idempotency-key": key], body: Data("{}".utf8), peerUID: 501)
    }
    func accept(_ kind: String, key: String = UUID().uuidString) async throws -> String {
        try await operations.accept(kind: kind, scope: "test \(kind)", request: request(key)).operationId
    }
    let key = UUID().uuidString
    let pull = try await accept("image.pull", key: key)
    let prune = try await accept("image.prune")
    let finished = try await accept("image.pull")
    try await operations.complete(id: finished, state: .succeeded, checkpoint: "content-verified")
    let unrelated = try await accept("volume.create")

    #expect(try await ImageControlRoutes.recover(operations: operations, state: state) == 2)

    let pulled = try await state.operation(id: pull)
    #expect(pulled.state == .failed && pulled.errorCode == "IMAGE_PULL_INTERRUPTED")
    #expect(pulled.resultJSON.map { Data($0.utf8) }.flatMap {
        try? JSONDecoder().decode([String: String].self, from: $0) }
        == ["reason": "the manager restarted during the pull; run the command again"])
    let pruned = try await state.operation(id: prune)
    #expect(pruned.state == .failed && pruned.errorCode == "IMAGE_PRUNE_INTERRUPTED")
    #expect(try await state.operation(id: finished).state == .succeeded)
    #expect(try await state.operation(id: unrelated).state == .pending)
    // A keyed retry gets the failed operation, not a pending one.
    let replay = try await operations.accept(
        kind: "image.pull", scope: "test image.pull", request: request(key))
    #expect(replay.replayed && replay.operationId == pull)
    #expect(try await ImageControlRoutes.recover(operations: operations, state: state) == 0)
}

@Test func theStartupSweepRemovesOnlyWhatACrashLeft() async throws {
    let root = try scratch("sweep")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let images = root.appendingPathComponent("images")
    let content = try ContentStore(root: images, state: state)
    let preparation = try ImagePreparationService(
        imageRoot: images, state: state, content: content,
        extractorExecutable: root.appendingPathComponent("unused"))
    @discardableResult
    func file(_ relative: String) throws -> URL {
        let url = images.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return url
    }
    func record(_ hex: String, kind: String, at relative: String) async throws {
        try await state.recordArtifact(ArtifactRecord(
            digest: "sha256:" + hex, kind: kind, relativePath: relative,
            logicalBytes: 1, verifiedAt: "2026-10-18T00:00:00.000Z"))
    }
    let (a, b, c, d) = (String(repeating: "a", count: 64), String(repeating: "b", count: 64),
                        String(repeating: "c", count: 64), String(repeating: "d", count: 64))
    let leftovers = [
        try file(".staging/0f0e"), try file(".staging/reference-1"),
        try file("prepared/.staging/ext4-1"), try file("prepared/.staging/key-1"),
        try file("prepared/.staging/channels/plan-1"), try file("prepared/.trash/1"),
        try file("blobs/sha256/" + a), try file("prepared/blobs/sha256/" + b),
    ]
    let outside = root.appendingPathComponent("outside")
    try Data("keep".utf8).write(to: outside)
    let link = images.appendingPathComponent(".staging/link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    let kept = [
        try file("blobs/sha256/" + c), try file("prepared/blobs/sha256/" + d),
        try file("bundles/sha256/\(c)/manifest.json"), try file("references/1.json"),
    ]
    try await record(c, kind: "oci-manifest", at: "blobs/sha256/" + c)
    try await record(d, kind: "prepared-ext4", at: "prepared/blobs/sha256/" + d)

    let swept = try await content.recover() + preparation.recover()

    #expect(swept == leftovers.count + 1)
    for url in leftovers + [link] {
        #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.path)")
    }
    for url in kept + [outside, images.appendingPathComponent("prepared/.staging/channels")] {
        #expect(FileManager.default.fileExists(atPath: url.path), "\(url.path)")
    }
    #expect(try await content.recover() + preparation.recover() == 0)
}
