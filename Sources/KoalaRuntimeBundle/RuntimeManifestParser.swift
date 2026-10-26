import Crypto
import Foundation
import KoalaSystem
import KoalaCore

public struct RuntimeTrustStore: Sendable {
    private let keys: [String: Curve25519.Signing.PublicKey]

    public init(keys: [String: Data]) throws {
        guard keys.count <= 64 else { throw RuntimeBundleError.resourceExhausted }
        var parsed: [String: Curve25519.Signing.PublicKey] = [:]
        for (keyID, bytes) in keys {
            guard Self.isValidKeyID(keyID), bytes.count == 32 else {
                throw RuntimeBundleError.untrusted
            }
            do {
                parsed[keyID] = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
            } catch {
                throw RuntimeBundleError.untrusted
            }
        }
        self.keys = parsed
    }

    func verify(keyID: String, signature: Data, payload: Data) throws {
        guard let key = keys[keyID] else { throw RuntimeBundleError.untrusted }
        guard key.isValidSignature(signature, for: payload) else {
            throw RuntimeBundleError.untrusted
        }
    }

    static func isValidKeyID(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count),
              let first = value.utf8.first,
              isAlphaNumeric(first) else { return false }
        return value.utf8.dropFirst().allSatisfy {
            isAlphaNumeric($0) || [0x2e, 0x5f, 0x3a, 0x2d].contains($0)
        }
    }

    private static func isAlphaNumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte)
            || (0x61...0x7a).contains(byte)
    }
}

struct RuntimeSignatureEnvelope: Equatable, Sendable {
    let keyID: String
    let payloadSHA256: String
    let signature: Data
}

enum RuntimeManifestParser {
    static func parseManifest(
        _ data: Data,
        limits: RuntimeBundleLimits
    ) throws -> (manifest: RuntimeManifest, canonical: Data) {
        let document: StrictJSONDocument
        do {
            document = try StrictJSONDocument.parse(
                data,
                maximumBytes: limits.maximumManifestBytes,
                maximumDepth: 32)
        } catch let error as StrictJSONDocumentError {
            if case .tooLarge = error { throw RuntimeBundleError.resourceExhausted }
            throw RuntimeBundleError.corrupt
        } catch {
            throw RuntimeBundleError.corrupt
        }
        guard data == document.canonicalData else { throw RuntimeBundleError.corrupt }
        let root = try object(
            document.root,
            required: [
                "schemaVersion", "runtimeDigest", "platform", "profileFamily",
                "koalaGuestProtocol", "upstreamAdapter", "deviceProfileMajor",
                "artifacts", "operations", "sandboxCompatibility", "filesystemBuilder",
            ],
            optional: ["reservedHostServices"])

        let platform = try string(root["platform"])
        let deviceProfileMajor = try integer(root["deviceProfileMajor"])
        guard try integer(root["schemaVersion"]) == 1,
              validDigest(try string(root["runtimeDigest"])),
              HostPlatform.knownGuests.contains(platform),
              let profile = RuntimeProfileFamily(rawValue: try string(root["profileFamily"])),
              HostPlatform.knownDeviceProfiles.contains(deviceProfileMajor) else {
            throw RuntimeBundleError.corrupt
        }

        let protocolObject = try object(
            root["koalaGuestProtocol"],
            required: ["minimum", "maximum", "transcriptSHA256"])
        let minimum = try protocolVersion(protocolObject["minimum"])
        let maximum = try protocolVersion(protocolObject["maximum"])
        guard minimum <= maximum,
              validHex(try string(protocolObject["transcriptSHA256"]), count: 64)
        else { throw RuntimeBundleError.corrupt }

        let adapterObject = try object(
            root["upstreamAdapter"],
            required: [
                "kind", "service", "port", "commit", "artifactDigest", "evidenceSHA256",
            ])
        let adapter = RuntimeUpstreamAdapter(
            kind: try boundedString(adapterObject["kind"]),
            service: try boundedString(adapterObject["service"]),
            port: try integer(adapterObject["port"]),
            commit: try string(adapterObject["commit"]),
            artifactDigest: try string(adapterObject["artifactDigest"]),
            evidenceSHA256: try string(adapterObject["evidenceSHA256"]))
        guard adapter.kind == "apple-containerization-v3",
              adapter.service == "com.apple.containerization.sandbox.v3",
              adapter.port == 1024,
              validHex(adapter.commit, count: 40),
              validDigest(adapter.artifactDigest),
              validHex(adapter.evidenceSHA256, count: 64) else {
            throw RuntimeBundleError.corrupt
        }

        let artifactNodes = try array(root["artifacts"])
        guard artifactNodes.count >= 3 else { throw RuntimeBundleError.corrupt }
        guard artifactNodes.count <= limits.maximumArtifacts else {
            throw RuntimeBundleError.resourceExhausted
        }
        var artifacts: [RuntimeArtifactDescriptor] = []
        var roles = Set<String>()
        var total: Int64 = 0
        for node in artifactNodes {
            let value = try object(node, required: ["role", "sha256", "sizeBytes"])
            let descriptor = RuntimeArtifactDescriptor(
                role: try boundedString(value["role"]),
                sha256: try string(value["sha256"]),
                sizeBytes: try integer(value["sizeBytes"]))
            guard validHex(descriptor.sha256, count: 64),
                  descriptor.sizeBytes >= 1,
                  roles.insert(descriptor.role).inserted else {
                throw RuntimeBundleError.corrupt
            }
            guard descriptor.sizeBytes <= limits.maximumArtifactBytes else {
                throw RuntimeBundleError.resourceExhausted
            }
            let (next, overflow) = total.addingReportingOverflow(descriptor.sizeBytes)
            guard !overflow, next <= limits.maximumTotalArtifactBytes else {
                throw RuntimeBundleError.resourceExhausted
            }
            total = next
            artifacts.append(descriptor)
        }

        let operationNodes = try array(root["operations"])
        let allowedOperations = Set(["prepare", "exec", "transfer", "stats", "ping", "shutdown"])
        guard operationNodes.count >= 3 else { throw RuntimeBundleError.corrupt }
        var operations: [String] = []
        var operationSet = Set<String>()
        for node in operationNodes {
            let value = try string(node)
            guard allowedOperations.contains(value), operationSet.insert(value).inserted else {
                throw RuntimeBundleError.corrupt
            }
            operations.append(value)
        }

        let sandboxObject = try object(
            root["sandboxCompatibility"],
            required: ["workerMechanism", "requiresProfileDigest"])
        let sandbox = RuntimeSandboxCompatibility(
            workerMechanism: try string(sandboxObject["workerMechanism"]),
            requiresProfileDigest: try boolean(sandboxObject["requiresProfileDigest"]))
        guard HostPlatform.knownWorkerMechanisms.contains(sandbox.workerMechanism),
              sandbox.requiresProfileDigest else {
            throw RuntimeBundleError.corrupt
        }

        var services: [String]?
        if let serviceNode = root["reservedHostServices"] {
            let nodes = try array(serviceNode)
            var seen = Set<String>()
            var values: [String] = []
            for node in nodes {
                let value = try string(node)
                guard value == "dev.koala.host-service.gpu.v1",
                      seen.insert(value).inserted else {
                    throw RuntimeBundleError.corrupt
                }
                values.append(value)
            }
            services = values
        }

        // L05B: a well-formed manifest for another host is incompatible, not
        // corrupt, so a host can say why it refuses it.
        guard platform == HostPlatform.guest else { throw RuntimeBundleError.incompatible(.platform) }
        guard deviceProfileMajor == HostPlatform.deviceProfileMajor else {
            throw RuntimeBundleError.incompatible(.deviceProfile)
        }
        guard sandbox.workerMechanism == HostPlatform.workerMechanism else {
            throw RuntimeBundleError.incompatible(.sandbox)
        }

        return (
            RuntimeManifest(
                runtimeDigest: try string(root["runtimeDigest"]),
                platform: platform,
                profileFamily: profile,
                koalaGuestProtocol: RuntimeGuestProtocol(
                    minimum: minimum,
                    maximum: maximum,
                    transcriptSHA256: try string(protocolObject["transcriptSHA256"])),
                upstreamAdapter: adapter,
                deviceProfileMajor: deviceProfileMajor,
                artifacts: artifacts,
                operations: operations,
                sandboxCompatibility: sandbox,
                filesystemBuilder: try boundedString(root["filesystemBuilder"]),
                reservedHostServices: services),
            document.canonicalData)
    }

    static func parseEnvelope(
        _ data: Data,
        limits: RuntimeBundleLimits
    ) throws -> RuntimeSignatureEnvelope {
        let document: StrictJSONDocument
        do {
            document = try StrictJSONDocument.parse(
                data,
                maximumBytes: limits.maximumSignatureBytes,
                maximumDepth: 4)
        } catch let error as StrictJSONDocumentError {
            if case .tooLarge = error { throw RuntimeBundleError.resourceExhausted }
            throw RuntimeBundleError.corrupt
        } catch {
            throw RuntimeBundleError.corrupt
        }
        guard data == document.canonicalData else { throw RuntimeBundleError.corrupt }
        let root = try object(
            document.root,
            required: [
                "schemaVersion", "algorithm", "keyId", "payloadSHA256", "signatureBase64",
            ])
        guard try integer(root["schemaVersion"]) == 1,
              try string(root["algorithm"]) == "ed25519" else {
            throw RuntimeBundleError.corrupt
        }
        let keyID = try string(root["keyId"])
        guard RuntimeTrustStore.isValidKeyID(keyID) else {
            throw RuntimeBundleError.corrupt
        }
        let payloadHash = try string(root["payloadSHA256"])
        guard validHex(payloadHash, count: 64) else {
            throw RuntimeBundleError.corrupt
        }
        let encoded = try string(root["signatureBase64"])
        guard let signature = Data(base64Encoded: encoded),
              signature.count == 64,
              signature.base64EncodedString() == encoded else {
            throw RuntimeBundleError.corrupt
        }
        return RuntimeSignatureEnvelope(
            keyID: keyID,
            payloadSHA256: payloadHash,
            signature: signature)
    }

    private static func protocolVersion(_ node: JSONNode?) throws -> RuntimeProtocolVersion {
        let value = try object(node, required: ["major", "minor"])
        let major = try integer(value["major"])
        let minor = try integer(value["minor"])
        guard major >= 1, minor >= 0 else { throw RuntimeBundleError.corrupt }
        return RuntimeProtocolVersion(major: major, minor: minor)
    }

    private static func object(
        _ node: JSONNode?,
        required: Set<String>,
        optional: Set<String> = []
    ) throws -> [String: JSONNode] {
        guard let node, case .object(let value) = node,
              required.isSubset(of: Set(value.keys)),
              Set(value.keys).isSubset(of: required.union(optional)) else {
            throw RuntimeBundleError.corrupt
        }
        return value
    }

    private static func array(_ node: JSONNode?) throws -> [JSONNode] {
        guard let node, case .array(let value) = node else {
            throw RuntimeBundleError.corrupt
        }
        return value
    }

    private static func string(_ node: JSONNode?) throws -> String {
        guard let node, case .string(let value) = node else {
            throw RuntimeBundleError.corrupt
        }
        return value
    }

    private static func boundedString(_ node: JSONNode?) throws -> String {
        let value = try string(node)
        guard (1...256).contains(value.count) else { throw RuntimeBundleError.corrupt }
        return value
    }

    private static func integer(_ node: JSONNode?) throws -> Int64 {
        guard let node, case .integer(let value) = node else {
            throw RuntimeBundleError.corrupt
        }
        return value
    }

    private static func boolean(_ node: JSONNode?) throws -> Bool {
        guard let node, case .bool(let value) = node else {
            throw RuntimeBundleError.corrupt
        }
        return value
    }

    private static func validDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:")
            && validHex(String(value.dropFirst(7)), count: 64)
    }

    private static func validHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }
}
