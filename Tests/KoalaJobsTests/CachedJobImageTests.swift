// C41 (#424): the job resolver takes a cached image without the registry,
// pulls only what isn't cached or doesn't fit, and says why a pull failed.
import Crypto
import Foundation
import KoalaSystem
import KoalaConfiguration
import KoalaCore
import KoalaImage
import KoalaRuntimeBundle
import Testing
@testable import KoalaJobs

private actor CacheAndRegistry: ProductionJobImagePulling {
    let state: StateStore
    let cachedImage: ResolvedImage?
    let pulledImage: ResolvedImage
    let pullError: Error?
    var cachedCalls: [(String, String)] = []
    var pullCalls: [(String, String)] = []
    /// C41A: the resolver's check, and the operations an image was kept for
    /// (as `resolveCached` keeps only an image that fits).
    var lastFits: (@Sendable (ResolvedImage) -> Bool)?
    var kept: [String] = []

    init(state: StateStore, cached: ResolvedImage?, pulled: ResolvedImage, pullError: Error? = nil) {
        self.state = state; self.cachedImage = cached; self.pulledImage = pulled; self.pullError = pullError
    }

    func cachedForProductionJob(
        reference: String, operationID: String,
        fits: @escaping @Sendable (ResolvedImage) -> Bool
    ) async -> ResolvedImage? {
        cachedCalls.append((reference, operationID))
        lastFits = fits
        guard let cachedImage, fits(cachedImage) else { return nil }
        kept.append(operationID)
        return cachedImage
    }

    func check() -> (@Sendable (ResolvedImage) -> Bool)? { lastFits }
    func keptFor() -> [String] { kept }

    func pullForProductionJob(reference: String, operationID: String) async throws -> ResolvedImage {
        pullCalls.append((reference, operationID))
        if let pullError { throw pullError }
        return pulledImage
    }

    func calls() -> (cached: [(String, String)], pulled: [(String, String)]) { (cachedCalls, pullCalls) }
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

private struct Setup {
    let root: URL
    let state: StateStore
    let bundles: RuntimeBundleStore
    let image: ResolvedImage

    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c41-resolver-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        state = try StateStore(root: root.appendingPathComponent("state"))
        let key = Curve25519.Signing.PrivateKey()
        bundles = try RuntimeBundleStore(
            root: root, trustStore: RuntimeTrustStore(keys: ["fixture": key.publicKey.rawRepresentation]))
        image = ResolvedImage(
            reference: "fixture/lean",
            manifestDigest: "sha256:" + String(repeating: "b", count: 64),
            configDigest: "sha256:" + String(repeating: "c", count: 64),
            layerDigests: [], compressedBytes: 1,
            prepared: PreparedImageInfo(
                cacheKey: "fixture", artifactDigest: "sha256:" + String(repeating: "a", count: 64),
                logicalBytes: 256 * 1_048_576, allocatedBytes: 4096,
                builderVersion: "fixture", formatVersion: "fixture"))
    }

    /// Resolves a job for `reference` (with `digest` pinned, if any). The
    /// runtime is missing on purpose: reaching RUNTIME_NOT_FOUND means the
    /// image step passed.
    func resolve(
        _ source: CacheAndRegistry, digest: String? = nil, report: Reports = Reports()
    ) async throws -> (String, String) {
        let resolver = try OCIProductionJobArtifactResolver(
            state: state, images: source, bundles: bundles,
            defaultRuntimeDigests: ["lean": "sha256:" + String(repeating: "d", count: 64)],
            storageRoot: root, report: { report.add($0) })
        let operationID = UUID().uuidString.lowercased()
        let identity = JobIdentity(
            operationID: operationID, vmID: UUID().uuidString.lowercased(),
            runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        let pin = digest.map { ",\"digest\":\"\($0)\"" } ?? ""
        let spec = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"cached-image","mode":"job","profile":"lean","image":{"kind":"oci","reference":"fixture/lean","platform":"\(HostPlatform.guest)"\(pin)},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256},"process":{"entrypoint":["/bin/true"]}}
        """.utf8))
        _ = try await state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: spec.canonicalData,
            requestDigest: operationID, resultJSON: Data("{}".utf8),
            createdAt: "2026-11-10T00:00:00.000Z"))
        do {
            _ = try await resolver.resolve(try await state.jobIntent(operationID: operationID))
            return (operationID, "resolved")
        } catch let error as ProductionJobComponentError {
            guard case .definite(let code) = error else { return (operationID, "\(error)") }
            return (operationID, code)
        }
    }
}

@Test func aCachedJobImageIsUsedWithoutAPull() async throws {
    let setup = try await Setup()
    defer { try? FileManager.default.removeItem(at: setup.root) }
    let source = CacheAndRegistry(state: setup.state, cached: setup.image, pulled: setup.image)
    let (operationID, outcome) = try await setup.resolve(source)
    #expect(outcome == "RUNTIME_NOT_FOUND")
    let calls = await source.calls()
    #expect(calls.cached.map(\.0) == ["fixture/lean"] && calls.cached.map(\.1) == [operationID])
    #expect(calls.pulled.isEmpty)
}

@Test func anImageThatIsntCachedOrDoesntFitIsPulled() async throws {
    let setup = try await Setup()
    defer { try? FileManager.default.removeItem(at: setup.root) }
    let image = setup.image
    // Not cached.
    let missing = CacheAndRegistry(state: setup.state, cached: nil, pulled: image)
    #expect(try await setup.resolve(missing).1 == "RUNTIME_NOT_FOUND")
    #expect(await missing.calls().pulled.count == 1)
    // Cached, but the spec pins another digest: the pull decides.
    let moved = CacheAndRegistry(state: setup.state, cached: image, pulled: image)
    #expect(try await setup.resolve(moved, digest: "sha256:" + String(repeating: "e", count: 64)).1
            == "IMAGE_INCOMPATIBLE")
    #expect(await moved.calls().pulled.count == 1)
    // Cached and pinned to its own digest: no pull.
    let pinned = CacheAndRegistry(state: setup.state, cached: image, pulled: image)
    #expect(try await setup.resolve(pinned, digest: image.manifestDigest).1 == "RUNTIME_NOT_FOUND")
    #expect(await pinned.calls().pulled.isEmpty)
    // Cached without a prepared image, or for another platform: pulled.
    for cached in [
        ResolvedImage(reference: image.reference, manifestDigest: image.manifestDigest,
                      configDigest: image.configDigest, layerDigests: [], compressedBytes: 1),
        ResolvedImage(reference: image.reference, manifestDigest: image.manifestDigest,
                      configDigest: image.configDigest, layerDigests: [], platform: "linux/s390x",
                      compressedBytes: 1, prepared: image.prepared),
    ] {
        let unfit = CacheAndRegistry(state: setup.state, cached: cached, pulled: image)
        #expect(try await setup.resolve(unfit).1 == "RUNTIME_NOT_FOUND")
        #expect(await unfit.calls().pulled.count == 1)
    }
}

@Test func aFailedPullSaysWhyInTheManagersLog() async throws {
    let setup = try await Setup()
    defer { try? FileManager.default.removeItem(at: setup.root) }
    let reports = Reports()
    let refused = CacheAndRegistry(
        state: setup.state, cached: nil, pulled: setup.image, pullError: ImageError.httpStatus(429))
    let (operationID, outcome) = try await setup.resolve(refused, report: reports)
    #expect(outcome == "IMAGE_PREPARATION_FAILED")
    #expect(reports.all.count == 1)
    let line = reports.all.first ?? ""
    #expect(line.contains("fixture/lean") && line.contains(operationID))
    #expect(line.hasSuffix("couldn't be pulled or prepared: registry returned HTTP 429"))

    // Text from the registry can't start a new line in the manager's log.
    let forged = Reports()
    let hostile = CacheAndRegistry(
        state: setup.state, cached: nil, pulled: setup.image,
        pullError: ImageError.unsupportedMediaType("x\n2026-11-10T00:00:00.000Z [koala-manager] forged"))
    #expect(try await setup.resolve(hostile, report: forged).1 == "IMAGE_PREPARATION_FAILED")
    #expect(forged.all.count == 1)
    #expect(!(forged.all.first ?? "\n").contains("\n"))
    #expect((forged.all.first ?? "").contains("x\\u{a}2026-11-10"))
}

// C41A: the resolver's check decides whether a cached image is kept for the
// operation; one that doesn't fit is pulled and reserves nothing.
@Test func onlyACachedImageThatFitsIsKeptForTheOperation() async throws {
    let setup = try await Setup()
    defer { try? FileManager.default.removeItem(at: setup.root) }
    let image = setup.image
    let unprepared = ResolvedImage(
        reference: image.reference, manifestDigest: image.manifestDigest,
        configDigest: image.configDigest, layerDigests: [], compressedBytes: 1)
    let otherPlatform = ResolvedImage(
        reference: image.reference, manifestDigest: image.manifestDigest,
        configDigest: image.configDigest, layerDigests: [], platform: "linux/s390x",
        compressedBytes: 1, prepared: image.prepared)

    // No pin: a fitting image is kept once, for this operation, and not pulled.
    let fitting = CacheAndRegistry(state: setup.state, cached: image, pulled: image)
    let (operationID, outcome) = try await setup.resolve(fitting)
    #expect(outcome == "RUNTIME_NOT_FOUND")
    #expect(await fitting.keptFor() == [operationID])
    #expect(await fitting.calls().pulled.isEmpty)
    let check = try #require(await fitting.check())
    #expect(check(image))
    #expect(!check(unprepared))
    #expect(!check(otherPlatform))

    // Pinned to another digest: the cached image doesn't fit, isn't kept, is
    // pulled instead.
    let moved = CacheAndRegistry(state: setup.state, cached: image, pulled: image)
    _ = try await setup.resolve(moved, digest: "sha256:" + String(repeating: "e", count: 64))
    #expect(await moved.keptFor().isEmpty)
    #expect(await moved.calls().pulled.count == 1)
    let pinnedElsewhere = try #require(await moved.check())
    #expect(!pinnedElsewhere(image))

    // Pinned to its own digest: it fits.
    let pinned = CacheAndRegistry(state: setup.state, cached: image, pulled: image)
    _ = try await setup.resolve(pinned, digest: image.manifestDigest)
    #expect(await pinned.keptFor().count == 1)
    #expect(await pinned.calls().pulled.isEmpty)

    // Not prepared, or for another platform: not kept, pulled.
    for unfit in [unprepared, otherPlatform] {
        let source = CacheAndRegistry(state: setup.state, cached: unfit, pulled: image)
        _ = try await setup.resolve(source)
        #expect(await source.keptFor().isEmpty)
        #expect(await source.calls().pulled.count == 1)
    }
}

// C41A: Docker Hub answers 401 for an image that doesn't exist, so a 401's
// log line says the image may not exist. Other errors keep their own text.
@Test func aRefusedLoginSaysTheImageMayNotExist() async throws {
    let setup = try await Setup()
    defer { try? FileManager.default.removeItem(at: setup.root) }
    let reports = Reports()
    let refused = CacheAndRegistry(
        state: setup.state, cached: nil, pulled: setup.image, pullError: ImageError.unauthorized)
    let (operationID, outcome) = try await setup.resolve(refused, report: reports)
    #expect(outcome == "IMAGE_PREPARATION_FAILED")
    #expect(reports.all == [
        "the image fixture/lean of operation \(operationID) couldn't be pulled or prepared: "
            + "registry authorization failed (the image doesn't exist, or it is private and needs a "
            + "registry login)",
    ])
}
