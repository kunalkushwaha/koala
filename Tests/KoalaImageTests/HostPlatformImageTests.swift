// L06G1: images are chosen for the host's own architecture (R26 as amended):
// linux/arm64 on Apple silicon and ARM64 Linux, linux/amd64 on x86_64 Linux.
import Crypto
import Foundation
import KoalaCore
import KoalaSystem
import Testing
@_spi(Testing) @testable import KoalaImage

private let other = HostPlatform.guestArchitecture == "amd64" ? "arm64" : "amd64"

@Test func hostPlatformMatchesTheHost() {
    #if arch(x86_64)
    #expect(HostPlatform.guest == "linux/amd64" && HostPlatform.hostArchitecture == "x86_64")
    #elseif arch(arm64)
    #expect(HostPlatform.guest == "linux/arm64" && HostPlatform.hostArchitecture == "arm64")
    #endif
    #expect(OCIPlatform(os: "linux", architecture: HostPlatform.guestArchitecture).isSupported)
    #expect(!OCIPlatform(os: "linux", architecture: other).isSupported)
    #expect(!OCIPlatform(os: "windows", architecture: HostPlatform.guestArchitecture).isSupported)
    #expect(OCIPlatform(os: "linux", architecture: "arm64", variant: "v8").isSupported == (HostPlatform.guestArchitecture == "arm64"))
    #expect(!OCIPlatform(os: "linux", architecture: HostPlatform.guestArchitecture, variant: "v7").isSupported)
    #expect(ImageError.unsupportedArchitecture.description == "OCI image has no \(HostPlatform.guest) manifest")
}

private final class NoLogins: RegistryCredentialStore, @unchecked Sendable {
    func store(_ credential: RegistryCredential) throws {}
    func load(id: String) throws -> RegistryCredential { throw CredentialStoreError.notFound }
    func delete(id: String) throws -> Bool { false }
}

private func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// An index of single-platform images (each its own config and layer) for
/// `architectures`, served by a test registry; then pulled.
private func pullIndex(_ architectures: [String]) async throws -> (ResolvedImage, [String: String]) {
    var manifests: [String: Data] = [:], blobs: [String: Data] = [:], byArchitecture: [String: String] = [:]
    var entries: [String] = []
    for architecture in architectures {
        let config = Data("{\"architecture\":\"\(architecture)\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}".utf8)
        let layer = Data("layer-\(architecture)".utf8)
        let manifest = Data("""
            {"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",\
            "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"\(digest(config))","size":\(config.count)},\
            "layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"\(digest(layer))","size":\(layer.count)}]}
            """.utf8)
        manifests[digest(manifest)] = manifest
        blobs[digest(config)] = config; blobs[digest(layer)] = layer
        byArchitecture[architecture] = digest(manifest)
        entries.append("{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"\(digest(manifest))\","
                       + "\"size\":\(manifest.count),\"platform\":{\"os\":\"linux\",\"architecture\":\"\(architecture)\"}}")
    }
    let index = Data("{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[\(entries.joined(separator: ","))]}".utf8)
    let registry = try StreamingTestRegistry { [manifests, blobs] method, path, _ in
        if method == "HEAD" { return .data(200, [:], Data()) }
        if path.hasSuffix("/manifests/v1") {
            return .data(200, ["Content-Type": "application/vnd.oci.image.index.v1+json", "Docker-Content-Digest": digest(index)], index)
        }
        for (name, body) in manifests where path.hasSuffix("/manifests/" + name) {
            return .data(200, ["Content-Type": "application/vnd.oci.image.manifest.v1+json", "Docker-Content-Digest": name], body)
        }
        for (name, body) in blobs where path.hasSuffix(name) { return .data(200, [:], body) }
        return .data(404, [:], Data())
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06g1-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let images = ImagePullService(http: registry.client(), content: content,
                                  credentials: CredentialUploadService(store: NoLogins()))
    return (try await images.pull(reference: "\(registry.host)/public/app:v1"), byArchitecture)
}

@Test func anIndexYieldsTheHostsArchitecture() async throws {
    let (image, manifests) = try await pullIndex([other, HostPlatform.guestArchitecture])
    #expect(image.manifestDigest == manifests[HostPlatform.guestArchitecture])
    #expect(image.platform == HostPlatform.guest)
    await #expect(throws: ImageError.unsupportedArchitecture) { _ = try await pullIndex([other]) }
}
