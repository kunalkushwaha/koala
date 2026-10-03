import Foundation
import KoalaCore

public enum PortableVMExport {
    public static func encode(
        _ configuration: VMConfigurationFile,
        resolvedProfile: VMConfigurationProfile,
        resolvedResources: VMResources,
        resolvedImageDigest: String,
        runtimeBundleDigest: String
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let original = try StrictJSONDocument.parse(try encoder.encode(configuration))
        guard case .object(var root) = original.root,
              case .object(var spec)? = root["spec"],
              case .object(var image)? = spec["image"] else {
            throw ConfigurationError(
                code: "INVALID_CONFIGURATION", pointer: "",
                message: "Stored VM configuration cannot be exported.")
        }
        image["digest"] = .string(resolvedImageDigest)
        spec["image"] = .object(image)
        spec["profile"] = .string(resolvedProfile.rawValue)
        spec["resources"] = .object([
            "vcpus": .integer(Int64(resolvedResources.vcpus)),
            "memoryMiB": .integer(Int64(resolvedResources.memoryMiB)),
            "diskMiB": .integer(Int64(resolvedResources.diskMiB)),
        ])
        spec["runtime"] = .object(["bundleDigest": .string(runtimeBundleDigest)])
        root["spec"] = .object(spec)
        let outputEncoder = JSONEncoder()
        outputEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let output = try outputEncoder.encode(JSONNode.object(root))
        let validated = try ConfigurationParser.validate(output)
        guard case .virtualMachine = validated.document else {
            throw ConfigurationError(
                code: "INVALID_CONFIGURATION", pointer: "/kind",
                message: "Stored VM configuration cannot be exported.")
        }
        return validated.canonicalData
    }
}
