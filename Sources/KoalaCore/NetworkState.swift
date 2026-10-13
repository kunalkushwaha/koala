import Foundation

// S01B2A: the network session each run was started with.

public struct RunNetworkRecord: Equatable, Sendable {
    public let runID: String
    public let policyDigest: String
    /// The listeners the helper bound, as canonical JSON (S01B2B renders them).
    public let publishedJSON: String
    public let attachedAt: String

    public init(runID: String, policyDigest: String, publishedJSON: String, attachedAt: String) {
        self.runID = runID; self.policyDigest = policyDigest
        self.publishedJSON = publishedJSON; self.attachedAt = attachedAt
    }
}

extension StateStore {
    /// Records the session of a run that has not finished yet; once only.
    public func recordRunNetwork(_ record: RunNetworkRecord) throws {
        try requireNonempty([record.runID, record.policyDigest, record.attachedAt])
        guard record.policyDigest.hasPrefix("sha256:") else {
            throw StateStoreError.invalidInput("policy digest")
        }
        try database.transaction {
            guard try database.scalarInt(
                "SELECT count(*) FROM runs WHERE id=? AND termination_confirmed_at IS NULL;",
                [.text(record.runID)]) == 1 else {
                throw StateStoreError.invalidInput("run is not live")
            }
            try database.execute(
                """
                INSERT INTO run_networks(run_id, policy_digest, published_json, attached_at)
                VALUES (?,?,?,?);
                """,
                [.text(record.runID), .text(record.policyDigest), .text(record.publishedJSON),
                 .text(record.attachedAt)])
        }
    }

    /// C09F1: a live run's rebuilt session replaces its record.
    public func replaceRunNetwork(_ record: RunNetworkRecord) throws {
        try requireNonempty([record.runID, record.policyDigest, record.attachedAt])
        guard record.policyDigest.hasPrefix("sha256:") else {
            throw StateStoreError.invalidInput("policy digest")
        }
        guard try database.execute(
            """
            UPDATE run_networks SET policy_digest=?, published_json=?, attached_at=?
            WHERE run_id=? AND run_id IN (SELECT id FROM runs WHERE termination_confirmed_at IS NULL);
            """,
            [.text(record.policyDigest), .text(record.publishedJSON), .text(record.attachedAt),
             .text(record.runID)]) == 1 else {
            throw StateStoreError.invalidInput("run is not live, or has no network")
        }
    }

    public func runNetwork(runID: String) throws -> RunNetworkRecord? {
        try database.rows(
            "SELECT run_id, policy_digest, published_json, attached_at FROM run_networks WHERE run_id=?;",
            [.text(runID)]).first.map {
                RunNetworkRecord(runID: $0.text("run_id") ?? "", policyDigest: $0.text("policy_digest") ?? "",
                                 publishedJSON: $0.text("published_json") ?? "[]",
                                 attachedAt: $0.text("attached_at") ?? "")
            }
    }
}
