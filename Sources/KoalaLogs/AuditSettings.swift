import Foundation

/// W08D1: the manager's `audit` settings. How long audit rows are kept is
/// set apart from completed-run log retention.
public struct AuditSettings: Decodable, Equatable, Sendable {
    public static let defaultDays = 30
    public static let dayBounds = 1...365

    public let retentionDays: Int

    public enum CodingKeys: String, CodingKey, CaseIterable {
        case retentionDays
    }

    public init(retentionDays: Int) throws {
        guard Self.dayBounds.contains(retentionDays) else { throw AuditSettingsError.retentionDays }
        self.retentionDays = retentionDays
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let days = try? values.decode(Int.self, forKey: .retentionDays) else {
            throw AuditSettingsError.retentionDays
        }
        try self.init(retentionDays: days)
    }

    /// The audit retention in seconds. Without settings it is the default,
    /// or the completed-log retention if that is longer, so history that a
    /// raised log retention used to keep is not shortened.
    public static func retention(_ settings: AuditSettings?, completedLogHours: Int) -> TimeInterval {
        if let settings { return TimeInterval(settings.retentionDays) * 86_400 }
        return max(TimeInterval(defaultDays) * 86_400, TimeInterval(completedLogHours) * 3_600)
    }
}

public enum AuditSettingsError: Error, Equatable, CustomStringConvertible {
    case retentionDays

    public var description: String {
        "audit.retentionDays (1 to \(AuditSettings.dayBounds.upperBound) days)"
    }
}
