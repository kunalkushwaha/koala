import KoalaSystem
import Foundation

public enum ConfigurationFileLoader {
    public static func load(at url: URL) throws -> ValidatedConfiguration {
        try ConfigurationParser.validate(readRegularFile(at: url))
    }

    public static func loadDaemonConfiguration(
        at url: URL, expectedUID: uid_t = geteuid()
    ) throws -> ValidatedConfiguration {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT {
            return try ConfigurationParser.validate(defaultDaemonConfiguration)
        }
        guard descriptor >= 0 else { throw fileError("CONFIGURATION_IO", "Unable to open daemon configuration.") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw fileError("CONFIGURATION_IO", "Unable to inspect daemon configuration.")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedUID,
              (status.st_mode & 0o7777) == 0o600 else {
            throw fileError(
                "INSECURE_CONFIGURATION_FILE",
                "Daemon configuration must be a current-user-owned mode-0600 regular file.")
        }
        let result = try ConfigurationParser.validate(read(descriptor: descriptor, status: status))
        guard case .daemon = result.document else {
            throw ConfigurationError(
                code: "INVALID_CONFIGURATION", pointer: "/kind",
                message: "Daemon configuration file must use kind DaemonConfiguration.")
        }
        return result
    }

    private static func readRegularFile(at url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw fileError("CONFIGURATION_IO", "Unable to open configuration.") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw fileError("CONFIGURATION_IO", "Configuration must be a regular file.")
        }
        return try read(descriptor: descriptor, status: status)
    }

    private static func read(descriptor: Int32, status: stat) throws -> Data {
        guard status.st_size >= 0,
              status.st_size <= Int64(ConfigurationParser.maximumDocumentBytes) else {
            throw ConfigurationError(
                code: "DOCUMENT_TOO_LARGE", pointer: "",
                message: "Configuration exceeds the 1048576-byte limit.")
        }
        var output = Data()
        output.reserveCapacity(Int(status.st_size))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let amount = LibC.read(descriptor, &buffer, buffer.count)
            if amount == 0 { break }
            guard amount > 0 else {
                if errno == EINTR { continue }
                throw fileError("CONFIGURATION_IO", "Unable to read configuration.")
            }
            guard output.count + amount <= ConfigurationParser.maximumDocumentBytes else {
                throw ConfigurationError(
                    code: "DOCUMENT_TOO_LARGE", pointer: "",
                    message: "Configuration exceeds the 1048576-byte limit.")
            }
            output.append(contentsOf: buffer[0..<amount])
        }
        return output
    }

    private static func fileError(_ code: String, _ message: String) -> ConfigurationError {
        ConfigurationError(code: code, pointer: "", message: message)
    }

    private static let defaultDaemonConfiguration = Data(#"""
    {
      "apiVersion":"koala.dev/v1alpha1",
      "kind":"DaemonConfiguration",
      "settings":{
        "logs":{"perRunMiB":16,"totalMiB":256,"completedRetentionHours":24},
        "diskAdmission":{
          "minimumHostReserveMiB":2048,
          "hostReservePercent":2,
          "jobGrowthHeadroomMiB":256,
          "persistentGrowthHeadroomMiB":1024
        }
      }
    }
    """#.utf8)
}
