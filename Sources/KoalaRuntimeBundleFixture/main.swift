import Foundation
import KoalaRuntimeBundle

private struct ArtifactReport: Codable {
    let role: String
    let sha256: String
    let sizeBytes: Int64
    let device: UInt64
    let inode: UInt64
}

private struct VerifyReport: Codable {
    let digest: String
    let keyID: String
    let profileFamily: String
    let manifestBytes: Int
    let artifacts: [ArtifactReport]
}

@main
struct KoalaRuntimeBundleFixture {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let command = arguments.first else { throw RuntimeBundleError.corrupt }
            switch command {
            case "verify":
                guard arguments.count == 5 else { throw RuntimeBundleError.corrupt }
                let store = try makeStore(arguments)
                let bundle = try store.verify(digest: arguments[2])
                let report = VerifyReport(
                    digest: bundle.manifest.runtimeDigest,
                    keyID: bundle.keyID,
                    profileFamily: bundle.manifest.profileFamily.rawValue,
                    manifestBytes: bundle.canonicalManifest.count,
                    artifacts: bundle.artifacts.sorted {
                        $0.descriptor.role < $1.descriptor.role
                    }.map {
                        ArtifactReport(
                            role: $0.descriptor.role,
                            sha256: $0.descriptor.sha256,
                            sizeBytes: $0.descriptor.sizeBytes,
                            device: $0.identity.device,
                            inode: $0.identity.inode)
                    })
                try write(report)
            case "availability":
                guard arguments.count == 8,
                      let profile = RuntimeProfileFamily(rawValue: arguments[3]) else {
                    throw RuntimeBundleError.corrupt
                }
                let store = try makeStore([
                    arguments[0], arguments[1], arguments[2], arguments[4], arguments[5],
                ])
                let current = try store.verify(digest: arguments[2])
                let capabilities = RuntimeHostCapabilities(
                    profileFamily: profile,
                    additionalArtifactRoles: commaSet(arguments[6]),
                    reservedHostServices: commaSet(arguments[7]))
                try write(store.availability(
                    current: current,
                    capabilities: capabilities))
            default:
                throw RuntimeBundleError.corrupt
            }
        } catch let error as RuntimeBundleError {
            FileHandle.standardError.write(Data((error.code + "\n").utf8))
            Foundation.exit(2)
        } catch {
            FileHandle.standardError.write(Data("INTERNAL\n".utf8))
            Foundation.exit(2)
        }
    }

    private static func makeStore(_ arguments: [String]) throws -> RuntimeBundleStore {
        guard arguments.count == 5,
              let key = data(hex: arguments[4]) else {
            throw RuntimeBundleError.untrusted
        }
        let trust = try RuntimeTrustStore(keys: [arguments[3]: key])
        return try RuntimeBundleStore(
            root: URL(fileURLWithPath: arguments[1], isDirectory: true),
            trustStore: trust)
    }

    private static func commaSet(_ value: String) -> Set<String> {
        value.isEmpty ? [] : Set(value.split(separator: ",").map(String.init))
    }

    private static func data(hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var result = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }

    private static func write<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
