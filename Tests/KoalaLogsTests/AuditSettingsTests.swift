import Foundation
import KoalaLogs
import Testing

// W08D1: audit retention is set apart from completed-run log retention.

private func decode(_ json: String) throws -> AuditSettings {
    try JSONDecoder().decode(AuditSettings.self, from: Data(json.utf8))
}

@Test func auditRetentionDaysAreBounded() throws {
    #expect(try decode(#"{"retentionDays": 1}"#).retentionDays == 1)
    #expect(try decode(#"{"retentionDays": 365}"#).retentionDays == 365)
    for bad in [#"{"retentionDays": 0}"#, #"{"retentionDays": 366}"#, #"{"retentionDays": -1}"#,
                #"{"retentionDays": "30"}"#, #"{"retentionDays": 30.5}"#, #"{"retentionDays": null}"#, "{}"] {
        #expect(throws: AuditSettingsError.retentionDays, "\(bad)") { try decode(bad) }
    }
    #expect(AuditSettingsError.retentionDays.description == "audit.retentionDays (1 to 365 days)")
}

@Test func auditRetentionFallsBackWithoutShorteningLogRetention() throws {
    let day: TimeInterval = 86_400
    #expect(AuditSettings.retention(try AuditSettings(retentionDays: 90), completedLogHours: 24) == 90 * day)
    // An explicit setting wins even when the log retention is longer.
    #expect(AuditSettings.retention(try AuditSettings(retentionDays: 7), completedLogHours: 2_160) == 7 * day)
    #expect(AuditSettings.retention(nil, completedLogHours: 24) == 30 * day)
    #expect(AuditSettings.retention(nil, completedLogHours: 2_160) == 90 * day)
    #expect(AuditSettings.retention(nil, completedLogHours: 721) == 721 * 3_600)
}
