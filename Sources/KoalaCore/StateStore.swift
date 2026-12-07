import KoalaSystem
import Crypto
import Foundation

public actor StateStore {
    public static let supportedSchemaVersion = 13

    @_spi(Testing) public static func bundledSchemaData() throws -> Data {
        guard let sql = StateMigrations.sql[1] else {
            throw StateStoreError.migrationFailed("bundled state-v1.sql missing")
        }
        return Data(sql.utf8)
    }

    @_spi(Testing) public static func bundledMigrationData(version: Int) throws -> Data {
        guard (2...supportedSchemaVersion).contains(version), let sql = StateMigrations.sql[version] else {
            throw StateStoreError.migrationFailed("bundled migration missing")
        }
        return Data(sql.utf8)
    }

    /// C53: the SQLite virtual-machine steps this store's statements have
    /// taken: a measure of rows read, whatever the plan.
    @_spi(Testing) public var statementSteps: Int64 { database.statementSteps }

    /// C53: runs SQL directly, to build large histories and to drop an index
    /// in tests. Never used outside tests.
    @_spi(Testing) public func executeForTesting(_ sql: String) throws {
        try database.executeScript(sql)
    }

    /// C53: the rows waiting for the audit projector, as "source:id", sorted.
    @_spi(Testing) public func auditPendingForTesting() throws -> [String] {
        try database.rows("SELECT source||':'||id AS row FROM audit_pending ORDER BY 1;")
            .compactMap { $0.text("row") }
    }

    public let root: URL
    public let databaseURL: URL
    public let managerID: String

    private let managerLock: ManagerLock
    let database: SQLiteConnection
    private let testing: StateStoreTestingOptions
    private let backupDirectory: URL
    private let emergencyReserveURL: URL

    public init(root: URL, managerID: String = UUID().uuidString.lowercased()) throws {
        try self.init(root: root, managerID: managerID, testing: StateStoreTestingOptions())
    }

    @_spi(Testing) public init(
        root: URL, managerID: String = UUID().uuidString.lowercased(),
        testing: StateStoreTestingOptions
    ) throws {
        self.root = root.standardizedFileURL
        self.databaseURL = self.root.appendingPathComponent("state.sqlite3")
        self.backupDirectory = self.root.appendingPathComponent("backups", isDirectory: true)
        self.emergencyReserveURL = self.root.appendingPathComponent("emergency.reserve")
        self.managerID = managerID
        self.testing = testing

        try FileManager.default.createDirectory(
            at: self.root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Self.requireOwnedDirectory(self.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.root.path)
        let startedAt = ISO8601DateFormatter().string(from: Date())
        self.managerLock = try ManagerLock(
            url: self.root.appendingPathComponent("manager.lock"),
            managerID: managerID, startedAt: startedAt)

        let existed = FileManager.default.fileExists(atPath: self.databaseURL.path)
        if existed { try Self.requireOwnedRegularFile(self.databaseURL) }
        self.database = try SQLiteConnection(path: self.databaseURL.path)
        do {
            let installedVersion = Int(try database.scalarInt("PRAGMA user_version;"))
            if installedVersion > Self.supportedSchemaVersion {
                throw StateStoreError.unsupportedDowngrade(
                    found: installedVersion, supported: Self.supportedSchemaVersion)
            }
            try database.configure()
            try Self.migrate(
                database: database, root: self.root, backupDirectory: backupDirectory,
                preexisting: existed, testing: testing)
            if let maximumPageCount = testing.maximumPageCount {
                try database.executeScript("PRAGMA max_page_count = \(maximumPageCount);")
            }
            try Self.ensureEmergencyReserve(
                at: emergencyReserveURL, byteCount: testing.emergencyReserveBytes)
            guard chmod(self.databaseURL.path, 0o600) == 0 else {
                throw StateStoreError.sqlite(code: errno, message: "secure database permissions")
            }
        } catch {
            database.close()
            throw error
        }
    }

    // MARK: File transfers (state v7)

    /// Accepts a transfer bound to the VM's current, unterminated run. A
    /// keyed retry with the same request returns the original transfer.
    public func createFileTransfer(_ request: FileTransferCreation) throws -> FileTransferAcceptance {
        try requireNonempty([request.id, request.operationID, request.vmID, request.runID,
                             request.guestPath, request.createdAt])
        guard (request.idempotencyKey == nil) == (request.requestDigest == nil) else {
            throw StateStoreError.invalidInput("incomplete transfer idempotency identity")
        }
        let scope = "file-transfer:\(request.vmID)"
        return try database.transaction {
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(request.createdAt)])
            if let key = request.idempotencyKey, let digest = request.requestDigest,
               let existing = try database.rows(
                    "SELECT request_digest,operation_id FROM idempotency_keys WHERE scope=? AND key=?;",
                    [.text(scope), .text(key)]).first {
                guard existing.text("request_digest") == digest,
                      let operationID = existing.text("operation_id"),
                      let row = try database.rows(
                        "SELECT id FROM file_transfers WHERE operation_id=?;",
                        [.text(operationID)]).first, let id = row.text("id") else {
                    throw StateStoreError.idempotencyConflict
                }
                return FileTransferAcceptance(
                    transfer: try fileTransferRecord(id: id), replayed: true)
            }
            guard let vm = try database.rows(
                "SELECT observed_state FROM vms WHERE id=? AND deleted_at IS NULL;",
                [.text(request.vmID)]).first else {
                throw StateStoreError.notFound("vm \(request.vmID)")
            }
            let current = try database.rows(
                """
                SELECT id FROM runs WHERE id=? AND vm_id=? AND termination_confirmed_at IS NULL;
                """, [.text(request.runID), .text(request.vmID)]).first
            guard current != nil,
                  ["Running", "Degraded"].contains(vm.text("observed_state") ?? "") else {
                throw StateStoreError.invalidState("STALE_RUN")
            }
            try database.execute(
                """
                INSERT INTO operations (id,vm_id,run_id,kind,state,checkpoint,created_at)
                VALUES (?,?,?,'file.transfer','pending','accepted',?);
                """, [.text(request.operationID), .text(request.vmID), .text(request.runID),
                       .text(request.createdAt)])
            if let key = request.idempotencyKey, let digest = request.requestDigest {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(digest), .text(request.operationID)])
            }
            try database.execute(
                """
                INSERT INTO file_transfers
                  (id,operation_id,vm_id,run_id,direction,guest_path,max_entries,
                   max_total_bytes,max_entry_bytes,replacement,state,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,'pending',?,?);
                """, [.text(request.id), .text(request.operationID), .text(request.vmID),
                       .text(request.runID), .text(request.direction.rawValue),
                       .text(request.guestPath), .integer(request.limits.maxEntries),
                       .integer(request.limits.maxTotalBytes),
                       .integer(request.limits.maxEntryBytes),
                       .text(request.replacement.rawValue), .text(request.createdAt),
                       .text(request.createdAt)])
            return FileTransferAcceptance(
                transfer: try fileTransferRecord(id: request.id), replayed: false)
        }
    }

    public func fileTransfer(id: String) throws -> FileTransferRecord {
        try fileTransferRecord(id: id)
    }

    /// Records receiver-acknowledged progress. Progress never moves
    /// backwards, and only pending/streaming/committing transfers advance.
    public func advanceFileTransfer(
        id: String, state: FileTransferState, acknowledgedBytes: Int64,
        acknowledgedEntries: Int64, at timestamp: String
    ) throws -> FileTransferRecord {
        guard [.streaming, .committing].contains(state) else {
            throw StateStoreError.invalidInput("transfer progress state")
        }
        return try database.transaction {
            let current = try fileTransferRecord(id: id)
            guard !current.state.isTerminal,
                  !(current.state == .committing && state == .streaming) else {
                throw StateStoreError.invalidState("transfer \(current.state.rawValue)")
            }
            guard acknowledgedBytes >= current.acknowledgedBytes,
                  acknowledgedEntries >= current.acknowledgedEntries,
                  acknowledgedBytes <= current.limits.maxTotalBytes,
                  acknowledgedEntries <= current.limits.maxEntries else {
                throw StateStoreError.invalidInput("transfer progress regression or limit")
            }
            try database.execute(
                """
                UPDATE file_transfers SET state=?,acknowledged_bytes=?,acknowledged_entries=?,
                  updated_at=? WHERE id=?;
                """, [.text(state.rawValue), .integer(acknowledgedBytes),
                       .integer(acknowledgedEntries), .text(timestamp), .text(id)])
            try database.execute(
                "UPDATE operations SET state='running',checkpoint=? WHERE id=?;",
                [.text(state.rawValue), .text(current.operationID)])
            return try fileTransferRecord(id: id)
        }
    }

    /// Completes a transfer only from `committing`, with the manifest digest
    /// the receiver acknowledged.
    public func completeFileTransfer(
        id: String, manifestDigest: String, at timestamp: String, retainUntil: String
    ) throws -> FileTransferRecord {
        guard manifestDigest.hasPrefix("sha256:"), manifestDigest.count == 71 else {
            throw StateStoreError.invalidInput("manifest digest")
        }
        return try database.transaction {
            let current = try fileTransferRecord(id: id)
            if current.state == .completed, current.manifestDigest == manifestDigest {
                return current
            }
            guard current.state == .committing else {
                throw StateStoreError.invalidState("transfer \(current.state.rawValue)")
            }
            try database.execute(
                """
                UPDATE file_transfers SET state='completed',manifest_digest=?,updated_at=?,
                  finished_at=?,retain_until=? WHERE id=?;
                """, [.text(manifestDigest), .text(timestamp), .text(timestamp),
                       .text(retainUntil), .text(id)])
            try database.execute(
                """
                UPDATE operations SET state='succeeded',checkpoint='completed',completed_at=?
                WHERE id=?;
                """, [.text(timestamp), .text(current.operationID)])
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(retainUntil), .text(current.operationID)])
            return try fileTransferRecord(id: id)
        }
    }

    /// Ends a nonterminal transfer as cancelled or failed with a stable code.
    public func endFileTransfer(
        id: String, cancelled: Bool, errorCode: String, at timestamp: String,
        retainUntil: String
    ) throws -> FileTransferRecord {
        try requireNonempty([errorCode])
        return try database.transaction {
            let current = try fileTransferRecord(id: id)
            if current.state.isTerminal { return current }
            let state: FileTransferState = cancelled ? .cancelled : .failed
            try database.execute(
                """
                UPDATE file_transfers SET state=?,error_code=?,updated_at=?,finished_at=?,
                  retain_until=? WHERE id=?;
                """, [.text(state.rawValue), .text(errorCode), .text(timestamp),
                       .text(timestamp), .text(retainUntil), .text(id)])
            try database.execute(
                """
                UPDATE operations SET state=?,checkpoint=?,error_code=?,completed_at=?
                WHERE id=?;
                """, [.text(cancelled ? "cancelled" : "failed"), .text(state.rawValue),
                       .text(errorCode), .text(timestamp), .text(current.operationID)])
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(retainUntil), .text(current.operationID)])
            return try fileTransferRecord(id: id)
        }
    }

    /// Transfers whose stream was in flight when the manager stopped.
    public func interruptedFileTransfers() throws -> [FileTransferRecord] {
        try database.rows(
            "SELECT id FROM file_transfers WHERE state IN ('streaming','committing') ORDER BY id;"
        ).compactMap { $0.text("id") }.map { try fileTransferRecord(id: $0) }
    }

    /// Ends every transfer whose stream was in flight when the manager stopped.
    /// The receiver's position cannot be re-established from a fresh shadow,
    /// so these fail explicitly. Callers first settle to-guest commits with
    /// the guest (FileTransferService.recoverInterrupted).
    public func failInterruptedFileTransfers(
        at timestamp: String, retainUntil: String
    ) throws -> [FileTransferRecord] {
        let ids = try database.rows(
            "SELECT id FROM file_transfers WHERE state IN ('streaming','committing') ORDER BY id;"
        ).compactMap { $0.text("id") }
        return try ids.map {
            try endFileTransfer(id: $0, cancelled: false, errorCode: "TRANSFER_INTERRUPTED",
                                at: timestamp, retainUntil: retainUntil)
        }
    }

    private func fileTransferRecord(id: String) throws -> FileTransferRecord {
        guard let row = try database.rows(
            """
            SELECT id,operation_id,vm_id,run_id,direction,guest_path,max_entries,
              max_total_bytes,max_entry_bytes,replacement,state,acknowledged_bytes,
              acknowledged_entries,manifest_digest,error_code,created_at,updated_at,
              finished_at,retain_until
            FROM file_transfers WHERE id=?;
            """, [.text(id)]).first else {
            throw StateStoreError.notFound("file transfer \(id)")
        }
        guard let operationID = row.text("operation_id"), let vmID = row.text("vm_id"),
              let runID = row.text("run_id"),
              let direction = row.text("direction").flatMap(FileTransferDirection.init),
              let guestPath = row.text("guest_path"),
              let maxEntries = row.integer("max_entries"),
              let maxTotal = row.integer("max_total_bytes"),
              let maxEntry = row.integer("max_entry_bytes"),
              let replacement = row.text("replacement").flatMap(FileTransferReplacement.init),
              let state = row.text("state").flatMap(FileTransferState.init),
              let bytes = row.integer("acknowledged_bytes"),
              let entries = row.integer("acknowledged_entries"),
              let created = row.text("created_at"), let updated = row.text("updated_at") else {
            throw StateStoreError.migrationFailed("invalid file transfer row")
        }
        return FileTransferRecord(
            id: id, operationID: operationID, vmID: vmID, runID: runID, direction: direction,
            guestPath: guestPath,
            limits: FileTransferLimits(
                maxEntries: maxEntries, maxTotalBytes: maxTotal, maxEntryBytes: maxEntry),
            replacement: replacement, state: state, acknowledgedBytes: bytes,
            acknowledgedEntries: entries, manifestDigest: row.text("manifest_digest"),
            errorCode: row.text("error_code"), createdAt: created, updatedAt: updated,
            finishedAt: row.text("finished_at"), retainUntil: row.text("retain_until"))
    }

    /// Grants for one spec generation, ordered by destination.
    public func shareGrants(vmID: String, generation: Int64? = nil) throws -> [ShareGrantRecord] {
        let resolved: Int64
        if let generation { resolved = generation } else {
            guard let row = try database.rows(
                "SELECT current_spec_generation FROM vms WHERE id=?;", [.text(vmID)]).first,
                  let current = row.integer("current_spec_generation") else {
                throw StateStoreError.notFound("vm \(vmID)")
            }
            resolved = current
        }
        return try database.rows(
            """
            SELECT source_path,destination,read_only,device,inode,owner_uid,mode,authorized_at,birth
            FROM share_grants WHERE vm_id=? AND generation=? ORDER BY destination;
            """, [.text(vmID), .integer(resolved)]).map { row in
                guard let source = row.text("source_path"),
                      let destination = row.text("destination"),
                      let readOnly = row.integer("read_only"),
                      let device = row.integer("device"), let inode = row.integer("inode"),
                      let owner = row.integer("owner_uid"), let mode = row.integer("mode"),
                      let authorizedAt = row.text("authorized_at") else {
                    throw StateStoreError.migrationFailed("invalid share grant row")
                }
                return ShareGrantRecord(
                    sourcePath: source, destination: destination, readOnly: readOnly == 1,
                    device: UInt64(bitPattern: device), inode: UInt64(bitPattern: inode),
                    ownerUID: UInt32(truncatingIfNeeded: owner),
                    mode: UInt16(truncatingIfNeeded: mode), authorizedAt: authorizedAt,
                    birth: row.text("birth"))
            }
    }

    /// Grants for the current generation, required to cover its spec shares
    /// exactly (a spec persisted before v6 has shares but no grants).
    public func bootShareGrants(vmID: String) throws -> [ShareGrantRecord] {
        guard let row = try database.rows(
            """
            SELECT s.normalized_json FROM vms v JOIN vm_specs s
              ON s.vm_id=v.id AND s.generation=v.current_spec_generation
            WHERE v.id=?;
            """, [.text(vmID)]).first, let spec = row.text("normalized_json") else {
            throw StateStoreError.notFound("vm \(vmID)")
        }
        let requested = try Self.specShares(spec)
        let grants = try shareGrants(vmID: vmID)
        for share in requested where !grants.contains(where: { $0.request == share }) {
            throw ShareGrantError.missingGrant(share.source)
        }
        return grants
    }

    /// Persists the grants for a new spec generation. The grant set must equal
    /// the spec's shares exactly, so shares can never be stored unauthorized.
    private func insertShareGrants(
        vmID: String, generation: Int64, specJSON: String, grants: [ShareGrantRecord]
    ) throws {
        let requested = try Self.specShares(specJSON)
        guard Set(requested) == Set(grants.map(\.request)),
              requested.count == grants.count else {
            throw StateStoreError.invalidInput("GRANT_REQUIRED: share grants must match spec shares")
        }
        for grant in grants {
            try database.execute(
                """
                INSERT INTO share_grants
                  (vm_id,generation,destination,source_path,read_only,device,inode,
                   owner_uid,mode,authorized_at,birth)
                VALUES (?,?,?,?,?,?,?,?,?,?,?);
                """, [.text(vmID), .integer(generation), .text(grant.destination),
                       .text(grant.sourcePath), .integer(grant.readOnly ? 1 : 0),
                       .integer(Int64(bitPattern: grant.device)),
                       .integer(Int64(bitPattern: grant.inode)),
                       .integer(Int64(grant.ownerUID)), .integer(Int64(grant.mode)),
                       .text(grant.authorizedAt), optional(grant.birth)])
        }
    }

    static func specShares(_ specJSON: String) throws -> [ShareGrantRequest] {
        guard let object = try JSONSerialization.jsonObject(
            with: Data(specJSON.utf8)) as? [String: Any] else {
            throw StateStoreError.invalidInput("spec must be an object")
        }
        guard let shares = object["shares"] else { return [] }
        guard let list = shares as? [[String: Any]] else {
            throw StateStoreError.invalidInput("spec shares must be an array")
        }
        return try list.map {
            guard let source = $0["source"] as? String,
                  let destination = $0["destination"] as? String,
                  let readOnly = $0["readOnly"] as? Bool else {
                throw StateStoreError.invalidInput("invalid spec share")
            }
            return ShareGrantRequest(source: source, destination: destination, readOnly: readOnly)
        }
    }

    deinit {
        // Keep the exclusive manager lock held until SQLite has released all
        // database and WAL descriptors.
        database.close()
    }

    public func createVM(_ request: VMCreation) throws -> VMSnapshot {
        try requireNonempty([
            request.id, request.name, request.imageDigest, request.runtimeDigest,
            request.profileID, request.operationID, request.createdAt,
        ])
        if request.mode == .job && request.cleanupPolicy != .remove {
            throw StateStoreError.invalidInput("job cleanup policy must be remove")
        }
        let spec = try CanonicalJSON.objectString(request.normalizedSpec)
        let snapshot = try database.transaction {
            try database.execute(
                """
                INSERT INTO vms
                  (id,name,mode,current_spec_generation,observed_state,cleanup_policy,created_at)
                VALUES (?,?,?,1,'Creating',?,?);
                """, [.text(request.id), .text(request.name), .text(request.mode.rawValue),
                       .text(request.cleanupPolicy.rawValue), .text(request.createdAt)])
            try database.execute(
                """
                INSERT INTO vm_specs
                  (vm_id,generation,normalized_json,image_digest,runtime_digest,profile_id,created_at)
                VALUES (?,1,?,?,?,?,?);
                """, [.text(request.id), .text(spec), .text(request.imageDigest),
                       .text(request.runtimeDigest), .text(request.profileID), .text(request.createdAt)])
            try pinRuntimeSpecIfRegistered(
                digest: request.runtimeDigest, vmID: request.id, generation: 1)
            try insertShareGrants(
                vmID: request.id, generation: 1, specJSON: spec,
                grants: request.shareGrants)
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,kind,state,checkpoint,created_at)
                VALUES (?,?,'create','pending','accepted',?);
                """, [.text(request.operationID), .text(request.id), .text(request.createdAt)])
            if request.mode == .job {
                try database.execute(
                    """
                    INSERT INTO cleanup_intents (vm_id,operation_id,state,checkpoint)
                    VALUES (?,?,'armed','created');
                    """, [.text(request.id), .text(request.operationID)])
            }
            crashIfRequested(.afterCreateRowsBeforeCommit)
            return try vmSnapshot(id: request.id)
        }
        crashIfRequested(.afterCreateCommit)
        return snapshot
    }

    /// W01F: a new spec generation keeps its image's root artifacts (the
    /// prepared OCI image or the catalog root), which the launch resolver
    /// looks up by `"<vmID>:<generation>"`. Runtime references move separately.
    private func carryImageArtifactReferences(vmID: String, from: Int64, to: Int64) throws {
        try database.execute(
            """
            INSERT OR IGNORE INTO artifact_refs(digest,owner_kind,owner_id)
            SELECT r.digest,'vm_spec',? FROM artifact_refs r JOIN artifacts a ON a.digest=r.digest
            WHERE r.owner_kind='vm_spec' AND r.owner_id=?
              AND a.kind IN ('prepared-ext4','catalog-root-ext4');
            """, [.text("\(vmID):\(to)"), .text("\(vmID):\(from)")])
    }

    @discardableResult
    @_spi(Testing) public func appendSpec(_ request: SpecAppend) throws -> Int64 {
        let spec = try CanonicalJSON.objectString(request.normalizedSpec)
        return try database.transaction {
            guard let row = try database.rows(
                """
                SELECT v.current_spec_generation,v.observed_state,s.profile_id
                FROM vms v JOIN vm_specs s
                  ON s.vm_id=v.id AND s.generation=v.current_spec_generation
                WHERE v.id=? AND v.deleted_at IS NULL;
                """, [.text(request.vmID)]).first,
                  let actual = row.integer("current_spec_generation") else {
                throw StateStoreError.notFound("vm \(request.vmID)")
            }
            guard row.text("observed_state") == VMObservedState.stopped.rawValue else {
                throw StateStoreError.invalidInput("VM must be stopped before spec replacement")
            }
            guard row.text("profile_id") == request.profileID else {
                throw StateStoreError.invalidInput("VM profile identity is immutable")
            }
            guard actual == request.expectedGeneration else {
                throw StateStoreError.generationConflict(
                    expected: request.expectedGeneration, actual: actual)
            }
            let generation = actual + 1
            try database.execute(
                """
                INSERT INTO vm_specs
                  (vm_id,generation,normalized_json,image_digest,runtime_digest,profile_id,created_at)
                VALUES (?,?,?,?,?,?,?);
                """, [.text(request.vmID), .integer(generation), .text(spec),
                       .text(request.imageDigest), .text(request.runtimeDigest),
                       .text(request.profileID), .text(request.createdAt)])
            try pinRuntimeSpecIfRegistered(
                digest: request.runtimeDigest, vmID: request.vmID,
                generation: generation)
            try carryImageArtifactReferences(vmID: request.vmID, from: actual, to: generation)
            try insertShareGrants(
                vmID: request.vmID, generation: generation, specJSON: spec,
                grants: request.shareGrants)
            let changed = try database.execute(
                "UPDATE vms SET current_spec_generation=? WHERE id=? AND current_spec_generation=?;",
                [.integer(generation), .text(request.vmID), .integer(actual)])
            guard changed == 1 else {
                throw StateStoreError.generationConflict(expected: actual, actual: actual + 1)
            }
            return generation
        }
    }

    @discardableResult
    public func replaceStoppedSpec(_ request: SpecAppend) throws -> Int64 {
        let spec = try CanonicalJSON.objectString(request.normalizedSpec)
        return try database.transaction {
            guard let row = try database.rows(
                """
                SELECT v.current_spec_generation,v.observed_state,
                       s.image_digest,s.runtime_digest,s.profile_id
                FROM vms v JOIN vm_specs s
                  ON s.vm_id=v.id AND s.generation=v.current_spec_generation
                WHERE v.id=? AND v.deleted_at IS NULL;
                """, [.text(request.vmID)]).first,
                  let actual = row.integer("current_spec_generation") else {
                throw StateStoreError.notFound("vm \(request.vmID)")
            }
            guard row.text("observed_state") == VMObservedState.stopped.rawValue else {
                throw StateStoreError.invalidInput("VM must be stopped before spec replacement")
            }
            guard actual == request.expectedGeneration else {
                throw StateStoreError.generationConflict(
                    expected: request.expectedGeneration, actual: actual)
            }
            guard row.text("image_digest") == request.imageDigest else {
                throw StateStoreError.invalidInput("base image identity is immutable")
            }
            guard row.text("runtime_digest") == request.runtimeDigest else {
                throw StateStoreError.invalidInput("runtime changes require runtime update")
            }
            guard row.text("profile_id") == request.profileID else {
                throw StateStoreError.invalidInput("VM profile identity is immutable")
            }
            let generation = actual + 1
            try database.execute(
                """
                INSERT INTO vm_specs
                  (vm_id,generation,normalized_json,image_digest,runtime_digest,profile_id,created_at)
                VALUES (?,?,?,?,?,?,?);
                """, [.text(request.vmID), .integer(generation), .text(spec),
                       .text(request.imageDigest), .text(request.runtimeDigest),
                       .text(request.profileID), .text(request.createdAt)])
            try pinRuntimeSpecIfRegistered(
                digest: request.runtimeDigest, vmID: request.vmID,
                generation: generation)
            try carryImageArtifactReferences(vmID: request.vmID, from: actual, to: generation)
            try insertShareGrants(
                vmID: request.vmID, generation: generation, specJSON: spec,
                grants: request.shareGrants)
            guard try database.execute(
                "UPDATE vms SET current_spec_generation=? WHERE id=? AND current_spec_generation=?;",
                [.integer(generation), .text(request.vmID), .integer(actual)]) == 1 else {
                throw StateStoreError.generationConflict(expected: actual, actual: actual + 1)
            }
            return generation
        }
    }

    public func beginRuntimeUpdate(
        _ request: RuntimeUpdateRequest
    ) throws -> RuntimeUpdateAcceptanceResult {
        try requireNonempty([
            request.operationID, request.vmID, request.targetRuntimeDigest,
            request.createdAt,
        ])
        guard request.expectedGeneration > 0,
              Self.validSHA256Digest(request.targetRuntimeDigest) else {
            throw StateStoreError.invalidInput("runtime update identity")
        }
        let hasAnyIdempotency = request.idempotencyScope != nil
            || request.idempotencyKey != nil || request.requestDigest != nil
        let hasAllIdempotency = request.idempotencyScope != nil
            && request.idempotencyKey != nil && request.requestDigest != nil
        guard !hasAnyIdempotency || hasAllIdempotency else {
            throw StateStoreError.invalidInput("incomplete idempotency identity")
        }
        if let key = request.idempotencyKey {
            guard !key.isEmpty, key.utf8.count <= 255 else {
                throw StateStoreError.invalidInput("idempotency key length")
            }
        }
        let result = try database.transaction {
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(request.createdAt)])
            if let scope = request.idempotencyScope,
               let key = request.idempotencyKey,
               let digest = request.requestDigest,
               let existing = try database.rows(
                    """
                    SELECT request_digest,operation_id FROM idempotency_keys
                    WHERE scope=? AND key=?;
                    """, [.text(scope), .text(key)]).first {
                guard existing.text("request_digest") == digest else {
                    throw StateStoreError.idempotencyConflict
                }
                guard let operationID = existing.text("operation_id") else {
                    throw StateStoreError.sqlite(code: 20, message: "idempotency operation missing")
                }
                let operation = try operationSnapshot(id: operationID)
                guard operation.kind == "runtime.update" else {
                    throw StateStoreError.idempotencyConflict
                }
                guard let vmID = operation.vmID else {
                    throw StateStoreError.sqlite(code: 20, message: "runtime update VM missing")
                }
                return RuntimeUpdateAcceptanceResult(
                    operation: operation, vmID: vmID,
                    intent: try? decodeRuntimeUpdateIntent(operationID: operationID),
                    replayed: true)
            }

            guard let row = try database.rows(
                """
                SELECT v.current_spec_generation,v.observed_state,s.runtime_digest
                FROM vms v JOIN vm_specs s
                  ON s.vm_id=v.id AND s.generation=v.current_spec_generation
                WHERE v.id=? AND v.deleted_at IS NULL;
                """, [.text(request.vmID)]).first,
                  let actual = row.integer("current_spec_generation"),
                  let state = row.text("observed_state"),
                  let currentDigest = row.text("runtime_digest") else {
                throw StateStoreError.notFound("vm \(request.vmID)")
            }
            guard actual == request.expectedGeneration else {
                throw StateStoreError.generationConflict(
                    expected: request.expectedGeneration, actual: actual)
            }
            try requireRuntimeUpdateState(vmID: request.vmID, state: state)
            guard try database.scalarInt(
                """
                SELECT count(*) FROM operations
                WHERE vm_id=? AND kind='runtime.update' AND state IN ('pending','running');
                """, [.text(request.vmID)]) == 0 else {
                throw StateStoreError.invalidState(state)
            }
            guard currentDigest != request.targetRuntimeDigest else {
                throw StateStoreError.invalidInput("runtime target is already selected")
            }
            guard try runtimeArtifactExists(request.targetRuntimeDigest) else {
                throw StateStoreError.artifactUnavailable
            }
            if request.rollback {
                let retained = try database.scalarInt(
                    """
                    SELECT count(*) FROM vm_specs
                    WHERE vm_id=? AND generation<? AND runtime_digest=?;
                    """, [.text(request.vmID), .integer(actual),
                           .text(request.targetRuntimeDigest)])
                guard retained > 0 else { throw StateStoreError.rollbackNotRetained }
            }
            let intent = RuntimeUpdateIntentSnapshot(
                schemaVersion: 1, operationID: request.operationID,
                vmID: request.vmID, expectedGeneration: actual,
                currentRuntimeDigest: currentDigest,
                targetRuntimeDigest: request.targetRuntimeDigest,
                rollback: request.rollback, createdAt: request.createdAt)
            let intentJSON = try canonicalObjectData(intent)
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,kind,state,checkpoint,result_json,created_at)
                VALUES (?,?,'runtime.update','pending','accepted',?,?);
                """, [.text(request.operationID), .text(request.vmID),
                       .text(String(decoding: intentJSON, as: UTF8.self)),
                       .text(request.createdAt)])
            if let scope = request.idempotencyScope,
               let key = request.idempotencyKey,
               let digest = request.requestDigest {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys
                      (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(digest),
                           .text(request.operationID)])
            }
            try database.execute(
                """
                INSERT INTO artifact_refs(digest,owner_kind,owner_id)
                VALUES (?,'operation',?);
                """, [.text(request.targetRuntimeDigest), .text(request.operationID)])
            crashIfRequested(.afterRuntimeUpdateAcceptanceRowsBeforeCommit)
            return RuntimeUpdateAcceptanceResult(
                operation: try operationSnapshot(id: request.operationID),
                vmID: request.vmID, intent: intent, replayed: false)
        }
        crashIfRequested(.afterRuntimeUpdateAcceptanceCommit)
        return result
    }

    public func replayRuntimeUpdate(
        scope: String, key: String, requestDigest: String, at timestamp: String
    ) throws -> RuntimeUpdateAcceptanceResult? {
        try requireNonempty([scope, key, requestDigest, timestamp])
        guard key.utf8.count <= 255 else {
            throw StateStoreError.invalidInput("idempotency key length")
        }
        return try database.transaction {
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(timestamp)])
            guard let existing = try database.rows(
                """
                SELECT request_digest,operation_id FROM idempotency_keys
                WHERE scope=? AND key=?;
                """, [.text(scope), .text(key)]).first else { return nil }
            guard existing.text("request_digest") == requestDigest else {
                throw StateStoreError.idempotencyConflict
            }
            guard let operationID = existing.text("operation_id") else {
                throw StateStoreError.sqlite(code: 20, message: "idempotency operation missing")
            }
            let operation = try operationSnapshot(id: operationID)
            guard operation.kind == "runtime.update" else {
                throw StateStoreError.idempotencyConflict
            }
            guard let vmID = operation.vmID else {
                throw StateStoreError.sqlite(code: 20, message: "runtime update VM missing")
            }
            return RuntimeUpdateAcceptanceResult(
                operation: operation, vmID: vmID,
                intent: try? decodeRuntimeUpdateIntent(operationID: operationID),
                replayed: true)
        }
    }

    public func runtimeUpdatesForRecovery() throws -> [RuntimeUpdateIntentSnapshot] {
        let rows = try database.rows(
            """
            SELECT id FROM operations
            WHERE kind='runtime.update' AND state IN ('pending','running')
            ORDER BY created_at,id;
            """)
        return try rows.map { row in
            guard let operationID = row.text("id") else {
                throw StateStoreError.sqlite(code: 20, message: "runtime update ID missing")
            }
            return try decodeRuntimeUpdateIntent(operationID: operationID)
        }
    }

    public func runtimeUpdateIntent(
        operationID: String
    ) throws -> RuntimeUpdateIntentSnapshot {
        try decodeRuntimeUpdateIntent(operationID: operationID)
    }

    public func commitRuntimeUpdate(
        operationID: String, completedAt: String, idempotencyExpiresAt: String
    ) throws -> RuntimeUpdateCommitResult {
        try requireNonempty([operationID, completedAt, idempotencyExpiresAt])
        let result = try database.transaction {
            let operation = try operationSnapshot(id: operationID)
            guard operation.kind == "runtime.update",
                  [.pending, .running].contains(operation.state) else {
                throw StateStoreError.invalidInput("runtime update is not active")
            }
            let intent = try decodeRuntimeUpdateIntent(operationID: operationID)
            guard let row = try database.rows(
                """
                SELECT v.current_spec_generation,v.observed_state,
                       s.normalized_json,s.image_digest,s.runtime_digest,s.profile_id
                FROM vms v JOIN vm_specs s
                  ON s.vm_id=v.id AND s.generation=v.current_spec_generation
                WHERE v.id=? AND v.deleted_at IS NULL;
                """, [.text(intent.vmID)]).first,
                  let generation = row.integer("current_spec_generation"),
                  let state = row.text("observed_state"),
                  let normalized = row.text("normalized_json"),
                  let imageDigest = row.text("image_digest"),
                  let runtimeDigest = row.text("runtime_digest"),
                  let profileID = row.text("profile_id") else {
                throw StateStoreError.notFound("vm \(intent.vmID)")
            }
            guard generation == intent.expectedGeneration,
                  runtimeDigest == intent.currentRuntimeDigest else {
                throw StateStoreError.generationConflict(
                    expected: intent.expectedGeneration, actual: generation)
            }
            try requireRuntimeUpdateState(vmID: intent.vmID, state: state)
            guard try database.scalarInt(
                """
                SELECT count(*) FROM operations
                WHERE vm_id=? AND kind='runtime.update'
                  AND state IN ('pending','running') AND id<>?;
                """, [.text(intent.vmID), .text(operationID)]) == 0 else {
                throw StateStoreError.invalidState(state)
            }
            guard try runtimeArtifactExists(intent.targetRuntimeDigest) else {
                throw StateStoreError.artifactUnavailable
            }
            if intent.rollback {
                let retained = try database.scalarInt(
                    """
                    SELECT count(*) FROM vm_specs
                    WHERE vm_id=? AND generation<? AND runtime_digest=?;
                    """, [.text(intent.vmID), .integer(generation),
                           .text(intent.targetRuntimeDigest)])
                guard retained > 0 else { throw StateStoreError.rollbackNotRetained }
            }
            guard generation < Int64.max else { throw StateStoreError.arithmeticOverflow }
            let next = generation + 1
            let updatedSpec = try Self.replacingRuntimeDigest(
                in: normalized, with: intent.targetRuntimeDigest)
            try database.execute(
                """
                INSERT INTO vm_specs
                  (vm_id,generation,normalized_json,image_digest,runtime_digest,profile_id,created_at)
                VALUES (?,?,?,?,?,?,?);
                """, [.text(intent.vmID), .integer(next), .text(updatedSpec),
                       .text(imageDigest), .text(intent.targetRuntimeDigest),
                       .text(profileID), .text(completedAt)])
            guard try database.execute(
                """
                UPDATE vms
                SET current_spec_generation=?,
                    observed_state=CASE WHEN observed_state='Failed' THEN 'Stopped'
                                        ELSE observed_state END
                WHERE id=? AND current_spec_generation=?;
                """, [.integer(next), .text(intent.vmID), .integer(generation)]) == 1 else {
                throw StateStoreError.generationConflict(
                    expected: generation, actual: generation + 1)
            }
            try database.execute(
                """
                INSERT OR IGNORE INTO artifact_refs(digest,owner_kind,owner_id)
                VALUES (?,'vm_spec',?);
                """, [.text(intent.targetRuntimeDigest), .text("\(intent.vmID):\(next)")])
            try carryImageArtifactReferences(vmID: intent.vmID, from: generation, to: next)
            try database.execute(
                """
                INSERT OR IGNORE INTO artifact_refs(digest,owner_kind,owner_id)
                VALUES (?,'rollback',?);
                """, [.text(runtimeDigest), .text("\(intent.vmID):\(generation)")])
            try database.execute(
                "DELETE FROM artifact_refs WHERE digest=? AND owner_kind='operation' AND owner_id=?;",
                [.text(intent.targetRuntimeDigest), .text(operationID)])
            let result = RuntimeUpdateCommitResult(
                vmId: intent.vmID, generation: next,
                runtimeDigest: intent.targetRuntimeDigest)
            let resultJSON = try canonicalObjectData(result)
            try database.execute(
                """
                UPDATE operations
                SET state='succeeded',checkpoint='committed',result_json=?,
                    error_code=NULL,completed_at=?
                WHERE id=?;
                """, [.text(String(decoding: resultJSON, as: UTF8.self)),
                       .text(completedAt), .text(operationID)])
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(idempotencyExpiresAt), .text(operationID)])
            crashIfRequested(.afterRuntimeUpdateCommitRowsBeforeCommit)
            return result
        }
        crashIfRequested(.afterRuntimeUpdateCommitCommit)
        return result
    }

    @discardableResult
    public func failRuntimeUpdate(
        operationID: String, errorCode: String, completedAt: String,
        idempotencyExpiresAt: String
    ) throws -> OperationSnapshot {
        try requireNonempty([operationID, errorCode, completedAt, idempotencyExpiresAt])
        return try database.transaction {
            let operation = try operationSnapshot(id: operationID)
            if [.succeeded, .failed, .cancelled].contains(operation.state) {
                return operation
            }
            guard operation.kind == "runtime.update" else {
                throw StateStoreError.invalidInput("operation is not a runtime update")
            }
            let intent = try decodeRuntimeUpdateIntent(operationID: operationID)
            try database.execute(
                "DELETE FROM artifact_refs WHERE digest=? AND owner_kind='operation' AND owner_id=?;",
                [.text(intent.targetRuntimeDigest), .text(operationID)])
            try database.execute(
                """
                UPDATE operations
                SET state='failed',checkpoint='verification-failed',error_code=?,completed_at=?
                WHERE id=?;
                """, [.text(errorCode), .text(completedAt), .text(operationID)])
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(idempotencyExpiresAt), .text(operationID)])
            return try operationSnapshot(id: operationID)
        }
    }

    public func createDisk(_ request: DiskCreation) throws {
        guard request.capacityBytes > 0 else {
            throw StateStoreError.invalidInput("disk capacity must be positive")
        }
        switch request.kind {
        case .writable where request.vmID == nil:
            throw StateStoreError.invalidInput("writable disk requires vmID")
        case .volume where request.vmID != nil || request.name == nil:
            throw StateStoreError.invalidInput("volume requires name and no vmID")
        default: break
        }
        try database.execute(
            """
            INSERT INTO disks
              (id,kind,name,vm_id,relative_path,file_identity,capacity_bytes,state)
            VALUES (?,?,?,?,?,?,?,'ready');
            """, [.text(request.id), .text(request.kind.rawValue), optional(request.name),
                   optional(request.vmID), .text(request.relativePath),
                   optional(request.fileIdentity), .integer(request.capacityBytes)])
    }

    public func beginDiskPreparation(
        _ request: DiskCreation, operationID: String, ownerInstanceID: String,
        createdAt: String
    ) throws -> DiskSnapshot {
        try validateDiskCreation(request)
        try requireNonempty([operationID, ownerInstanceID, createdAt])
        try database.transaction {
            try database.execute(
                """
                INSERT INTO disks
                  (id,kind,name,vm_id,relative_path,file_identity,capacity_bytes,state)
                VALUES (?,?,?,?,?,NULL,?,'preparing');
                """, [.text(request.id), .text(request.kind.rawValue), optional(request.name),
                       optional(request.vmID), .text(request.relativePath),
                       .integer(request.capacityBytes)])
            try database.execute(
                """
                INSERT INTO leases
                  (id,disk_id,operation_id,owner_instance_id,acquired_at)
                VALUES (?,?,?,?,?);
                """, [.text("disk-prepare-\(request.id)"), .text(request.id),
                       .text(operationID), .text(ownerInstanceID), .text(createdAt)])
        }
        return try disk(id: request.id)
    }

    public func finishDiskPreparation(
        id: String, fileIdentity: String, completedAt: String
    ) throws -> DiskSnapshot {
        try requireNonempty([id, fileIdentity, completedAt])
        try database.transaction {
            let changed = try database.execute(
                "UPDATE disks SET file_identity=?,state='ready' WHERE id=? AND state='preparing';",
                [.text(fileIdentity), .text(id)])
            guard changed == 1 else { throw StateStoreError.invalidInput("disk is not preparing") }
            try database.execute(
                "UPDATE leases SET released_at=? WHERE disk_id=? AND operation_id IS NOT NULL AND released_at IS NULL;",
                [.text(completedAt), .text(id)])
        }
        return try disk(id: id)
    }

    public func attachDisk(
        diskID: String, vmID: String, destination: String, readOnly: Bool
    ) throws {
        try requireNonempty([diskID, vmID, destination])
        guard destination.hasPrefix("/"), !destination.contains("//"),
              !destination.split(separator: "/").contains("..") else {
            throw StateStoreError.invalidInput("invalid volume destination")
        }
        guard let row = try database.rows(
            "SELECT kind,state FROM disks WHERE id=?;", [.text(diskID)]).first,
              row.text("kind") == DiskKind.volume.rawValue,
              row.text("state") == DiskState.ready.rawValue else {
            throw StateStoreError.notFound("ready volume \(diskID)")
        }
        try database.execute(
            "INSERT INTO disk_attachments(disk_id,vm_id,destination,read_only) VALUES (?,?,?,?);",
            [.text(diskID), .text(vmID), .text(destination), .integer(readOnly ? 1 : 0)])
    }

    public func detachDisk(diskID: String, vmID: String) throws {
        guard try database.execute(
            "DELETE FROM disk_attachments WHERE disk_id=? AND vm_id=?;",
            [.text(diskID), .text(vmID)]) == 1 else {
            throw StateStoreError.notFound("disk attachment")
        }
    }

    public func beginDiskDeletion(
        id: String, operationID: String, ownerInstanceID: String, createdAt: String
    ) throws -> DiskSnapshot {
        try beginDiskDeletion(
            id: id, expectedKind: .volume, operationID: operationID,
            ownerInstanceID: ownerInstanceID, createdAt: createdAt)
    }

    public func beginWritableDiskDeletion(
        id: String, operationID: String, ownerInstanceID: String, createdAt: String
    ) throws -> DiskSnapshot {
        try beginDiskDeletion(
            id: id, expectedKind: .writable, operationID: operationID,
            ownerInstanceID: ownerInstanceID, createdAt: createdAt)
    }

    private func beginDiskDeletion(
        id: String, expectedKind: DiskKind, operationID: String,
        ownerInstanceID: String, createdAt: String
    ) throws -> DiskSnapshot {
        try requireNonempty([id, operationID, ownerInstanceID, createdAt])
        try database.transaction {
            guard let row = try database.rows(
                "SELECT kind,state FROM disks WHERE id=?;", [.text(id)]).first,
                  row.text("kind") == expectedKind.rawValue,
                  row.text("state") == DiskState.ready.rawValue else {
                throw StateStoreError.notFound("ready disk \(id)")
            }
            guard try database.scalarInt(
                "SELECT count(*) FROM disk_attachments WHERE disk_id=?;", [.text(id)]) == 0 else {
                throw StateStoreError.constraint("volume is attached")
            }
            guard try database.scalarInt(
                "SELECT count(*) FROM leases WHERE disk_id=? AND released_at IS NULL;", [.text(id)]) == 0 else {
                throw StateStoreError.constraint("volume is leased")
            }
            try database.execute("UPDATE disks SET state='deleting' WHERE id=?;", [.text(id)])
            try database.execute(
                """
                INSERT INTO leases(id,disk_id,operation_id,owner_instance_id,acquired_at)
                VALUES (?,?,?,?,?);
                """, [.text("disk-delete-\(id)"), .text(id), .text(operationID),
                       .text(ownerInstanceID), .text(createdAt)])
        }
        return try disk(id: id)
    }

    public func finishDiskDeletion(id: String, completedAt: String) throws -> DiskSnapshot {
        try database.transaction {
            guard try database.execute(
                "UPDATE disks SET state='deleted' WHERE id=? AND state='deleting';",
                [.text(id)]) == 1 else {
                throw StateStoreError.invalidInput("disk is not deleting")
            }
            try database.execute(
                "UPDATE leases SET released_at=? WHERE disk_id=? AND operation_id IS NOT NULL AND released_at IS NULL;",
                [.text(completedAt), .text(id)])
        }
        return try disk(id: id)
    }

    public func disk(id: String) throws -> DiskSnapshot {
        guard let row = try database.rows(
            """
            SELECT d.*,
              (SELECT count(*) FROM leases l WHERE l.disk_id=d.id AND l.released_at IS NULL) live_leases,
              (SELECT l.operation_id FROM leases l WHERE l.disk_id=d.id AND l.released_at IS NULL
               AND l.operation_id IS NOT NULL LIMIT 1) operation_id
            FROM disks d WHERE d.id=?;
            """, [.text(id)]).first else { throw StateStoreError.notFound("disk \(id)") }
        return try diskSnapshot(row)
    }

    public func hasLiveDiskLease(runID: String, diskID: String) throws -> Bool {
        try requireNonempty([runID, diskID])
        return try database.scalarInt(
            """
            SELECT count(*) FROM leases
            WHERE run_id=? AND disk_id=? AND released_at IS NULL;
            """, [.text(runID), .text(diskID)]) == 1
    }

    public func disks(includeDeleted: Bool = false) throws -> [DiskSnapshot] {
        let clause = includeDeleted ? "" : " WHERE d.state <> 'deleted'"
        let rows = try database.rows(
            """
            SELECT d.*,
              (SELECT count(*) FROM leases l WHERE l.disk_id=d.id AND l.released_at IS NULL) live_leases,
              (SELECT l.operation_id FROM leases l WHERE l.disk_id=d.id AND l.released_at IS NULL
               AND l.operation_id IS NOT NULL LIMIT 1) operation_id
            FROM disks d\(clause) ORDER BY d.id;
            """)
        return try rows.map(diskSnapshot)
    }

    public func writableDisks(
        vmID: String, includeDeleted: Bool = false
    ) throws -> [DiskSnapshot] {
        try requireNonempty([vmID])
        let stateClause = includeDeleted ? "" : " AND d.state<>'deleted'"
        let rows = try database.rows(
            """
            SELECT d.*,
              (SELECT count(*) FROM leases l WHERE l.disk_id=d.id AND l.released_at IS NULL)
                live_leases,
              (SELECT l.operation_id FROM leases l WHERE l.disk_id=d.id
               AND l.released_at IS NULL AND l.operation_id IS NOT NULL LIMIT 1) operation_id
            FROM disks d WHERE d.kind='writable' AND d.vm_id=?\(stateClause)
            ORDER BY d.id;
            """, [.text(vmID)])
        return try rows.map(diskSnapshot)
    }

    public func markVMStopped(_ vmID: String) throws {
        let changed = try database.execute(
            "UPDATE vms SET observed_state='Stopped' WHERE id=? AND observed_state='Creating';",
            [.text(vmID)])
        guard changed == 1 else { throw StateStoreError.notFound("creating vm \(vmID)") }
    }

    public func completeCreation(
        vmID: String, operationID: String, completedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([vmID, operationID, completedAt])
        try database.transaction {
            try requireOperation(
                id: operationID, vmID: vmID, runID: nil,
                kinds: ["create"], states: [.pending, .running])
            guard try database.execute(
                "UPDATE vms SET observed_state='Stopped' WHERE id=? AND observed_state='Creating';",
                [.text(vmID)]) == 1 else {
                throw StateStoreError.invalidInput("VM is not creating")
            }
            try finishOperation(
                id: operationID, state: .succeeded,
                checkpoint: "creation-complete", completedAt: completedAt)
        }
        return try vmSnapshot(id: vmID)
    }

    public func failCreation(
        vmID: String, operationID: String, errorCode: String,
        completedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([vmID, operationID, errorCode, completedAt])
        try database.transaction {
            try requireOperation(
                id: operationID, vmID: vmID, runID: nil,
                kinds: ["create"], states: [.pending, .running])
            guard let row = try database.rows(
                "SELECT mode,observed_state FROM vms WHERE id=? AND deleted_at IS NULL;",
                [.text(vmID)]).first,
                  row.text("observed_state") == VMObservedState.creating.rawValue,
                  let modeRaw = row.text("mode"), let mode = VMMode(rawValue: modeRaw) else {
                throw StateStoreError.invalidInput("VM is not creating")
            }
            let destination: VMObservedState = mode == .job ? .deleting : .failed
            try database.execute(
                "UPDATE vms SET observed_state=? WHERE id=?;",
                [.text(destination.rawValue), .text(vmID)])
            if mode == .job {
                guard try database.execute(
                    """
                    UPDATE cleanup_intents
                    SET state='removing',checkpoint='creation-failed',last_error=?,
                        retry_after=NULL,attempt_count=0
                    WHERE vm_id=? AND state='armed';
                    """, [.text(errorCode), .text(vmID)]) == 1 else {
                    throw StateStoreError.constraint("job cleanup intent missing")
                }
            }
            try finishOperation(
                id: operationID, state: .failed, checkpoint: "creation-failed",
                errorCode: errorCode, completedAt: completedAt)
        }
        return try vmSnapshot(id: vmID)
    }

    public func cancelCreation(
        vmID: String, operationID: String, completedAt: String,
        idempotencyExpiresAt: String? = nil
    ) throws -> VMSnapshot {
        try requireNonempty([vmID, operationID, completedAt])
        try database.transaction {
            try requireOperation(
                id: operationID, vmID: vmID, runID: nil,
                kinds: ["create"], states: [.pending, .running])
            guard let row = try database.rows(
                "SELECT observed_state FROM vms WHERE id=? AND deleted_at IS NULL;",
                [.text(vmID)]).first,
                  row.text("observed_state") == VMObservedState.creating.rawValue else {
                throw StateStoreError.invalidInput("VM is not creating")
            }
            try database.execute(
                "UPDATE vms SET observed_state='Deleting' WHERE id=?;", [.text(vmID)])
            if try database.scalarInt(
                "SELECT count(*) FROM cleanup_intents WHERE vm_id=?;", [.text(vmID)]) == 0 {
                try database.execute(
                    """
                    INSERT INTO cleanup_intents
                      (vm_id,operation_id,state,checkpoint)
                    VALUES (?,?,'removing','creation-cancelled');
                    """, [.text(vmID), .text(operationID)])
            } else {
                guard try database.execute(
                    """
                    UPDATE cleanup_intents SET operation_id=?,state='removing',
                        checkpoint='creation-cancelled',retry_after=NULL,last_error=NULL,
                        attempt_count=0
                    WHERE vm_id=? AND state='armed';
                    """, [.text(operationID), .text(vmID)]) == 1 else {
                    throw StateStoreError.constraint("cleanup intent cannot be cancelled")
                }
            }
            try finishOperation(
                id: operationID, state: .cancelled,
                checkpoint: "creation-cancelled", completedAt: completedAt,
                idempotencyExpiresAt: idempotencyExpiresAt)
        }
        return try vmSnapshot(id: vmID)
    }

    public func markRunReady(
        runID: String, ownerInstanceID: String, completedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([runID, ownerInstanceID, completedAt])
        let vmID = try database.transaction {
            let identity = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID,
                states: [.starting])
            guard let operationID = try database.rows(
                """
                SELECT id FROM operations
                WHERE run_id=? AND kind='start' AND state='running';
                """, [.text(runID)]).first?.text("id") else {
                throw StateStoreError.notFound("running start operation")
            }
            try database.execute(
                "UPDATE vms SET observed_state='Running' WHERE id=?;",
                [.text(identity.vmID)])
            try finishOperation(
                id: operationID, state: .succeeded,
                checkpoint: "guest-ready", completedAt: completedAt)
            return identity.vmID
        }
        return try vmSnapshot(id: vmID)
    }

    public func markRunDegraded(
        runID: String, ownerInstanceID: String
    ) throws -> VMSnapshot {
        try transitionLiveRun(
            runID: runID, ownerInstanceID: ownerInstanceID,
            from: [.running], to: .degraded)
    }

    public func markRunRecovered(
        runID: String, ownerInstanceID: String
    ) throws -> VMSnapshot {
        try transitionLiveRun(
            runID: runID, ownerInstanceID: ownerInstanceID,
            from: [.degraded], to: .running)
    }

    /// `recovering`: S04A1. A manager that stopped between launching a
    /// worker and binding its identity left the run unbound; recovery binds
    /// the identity from the runtime's spawn record, in `Starting`, or in
    /// `TerminationUnknown` (where an older manager left such a run).
    public func bindRunProcessIdentity(
        runID: String, ownerInstanceID: String, pid: Int32, startIdentity: String,
        recovering: Bool = false
    ) throws -> RunSnapshot {
        try requireNonempty([runID, ownerInstanceID, startIdentity])
        guard pid > 0 else {
            throw StateStoreError.invalidInput("worker PID must be positive")
        }
        try database.transaction {
            _ = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID,
                states: recovering ? [.starting, .terminationUnknown] : [.starting])
            guard let row = try database.rows(
                "SELECT owner_pid,owner_start_identity FROM runs WHERE id=?;",
                [.text(runID)]).first else {
                throw StateStoreError.notFound("run \(runID)")
            }
            if let existingPID = row.integer("owner_pid"),
               let existingStart = row.text("owner_start_identity") {
                guard existingPID == Int64(pid), existingStart == startIdentity else {
                    throw StateStoreError.constraint("worker process identity already bound")
                }
                return
            }
            guard row.integer("owner_pid") == nil,
                  row.text("owner_start_identity") == nil,
                  try database.execute(
                    """
                    UPDATE runs SET owner_pid=?,owner_start_identity=?
                    WHERE id=? AND owner_instance_id=? AND owner_pid IS NULL
                      AND owner_start_identity IS NULL;
                    """, [.integer(Int64(pid)), .text(startIdentity), .text(runID),
                           .text(ownerInstanceID)]) == 1 else {
                throw StateStoreError.constraint("partial worker process identity")
            }
        }
        return try runSnapshot(id: runID)
    }

    public func beginReconciliation(
        _ request: LifecycleOperationRequest
    ) throws -> OperationSnapshot {
        try requireNonempty([
            request.id, request.vmID, request.runID ?? "", request.kind,
            request.createdAt,
        ])
        guard request.kind == "reconcile", let runID = request.runID else {
            throw StateStoreError.invalidInput("reconcile operation identity")
        }
        return try database.transaction {
            if let existing = try existingMatchingOperation(request) { return existing }
            _ = try requireLiveRun(
                runID: runID, vmID: request.vmID,
                states: [.starting, .running, .degraded, .stopping, .terminationUnknown])
            guard try database.scalarInt(
                """
                SELECT count(*) FROM operations
                WHERE vm_id=? AND state IN ('pending','running')
                  AND kind IN ('start','stop','cancel-start','pressure-stop',
                               'execution-enforcement','reconcile');
                """, [.text(request.vmID)]) == 0 else {
                throw StateStoreError.constraint("live operation blocks reconciliation")
            }
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,created_at)
                VALUES (?,?,?,'reconcile','running','reconciliation-started',?);
                """, [.text(request.id), .text(request.vmID), .text(runID),
                       .text(request.createdAt)])
            return try operationSnapshot(id: request.id)
        }
    }

    public func markRunReattached(
        runID: String, ownerInstanceID: String, operationID: String,
        observedState: VMObservedState, completedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([runID, ownerInstanceID, operationID, completedAt])
        guard observedState == .running || observedState == .degraded else {
            throw StateStoreError.invalidInput("reattachment requires live state")
        }
        let vmID = try database.transaction {
            let identity = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID,
                states: [.terminationUnknown])
            try requireOperation(
                id: operationID, vmID: identity.vmID, runID: runID,
                kinds: ["reconcile"], states: [.running])
            try database.execute(
                "UPDATE vms SET observed_state=? WHERE id=?;",
                [.text(observedState.rawValue), .text(identity.vmID)])
            try finishOperation(
                id: operationID, state: .succeeded,
                checkpoint: "worker-reattached", completedAt: completedAt)
            return identity.vmID
        }
        return try vmSnapshot(id: vmID)
    }

    public func beginStop(_ request: LifecycleOperationRequest) throws -> OperationSnapshot {
        try requireNonempty([
            request.id, request.vmID, request.runID ?? "", request.kind, request.createdAt,
        ])
        guard request.kind == "stop" || request.kind == "cancel-start"
                || request.kind == "pressure-stop"
                || request.kind == "execution-enforcement" else {
            throw StateStoreError.invalidInput("unsupported stop operation kind")
        }
        return try database.transaction {
            if let existing = try existingMatchingOperation(request) {
                return existing
            }
            guard let runID = request.runID else {
                throw StateStoreError.invalidInput("stop requires run")
            }
            _ = try requireLiveRun(
                runID: runID, vmID: request.vmID,
                states: [.starting, .running, .degraded, .terminationUnknown])
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,created_at)
                VALUES (?,?,?,?,'running','stop-requested',?);
                """, [.text(request.id), .text(request.vmID), .text(runID),
                       .text(request.kind), .text(request.createdAt)])
            try database.execute(
                "UPDATE vms SET observed_state='Stopping' WHERE id=?;",
                [.text(request.vmID)])
            try database.execute(
                """
                UPDATE cleanup_intents SET state='waiting_termination',
                    checkpoint='stop-requested',retry_after=NULL,last_error=NULL,
                    attempt_count=0
                WHERE vm_id=? AND state='armed';
                """, [.text(request.vmID)])
            return try operationSnapshot(id: request.id)
        }
    }

    public func recordTerminationUnknown(
        runID: String, ownerInstanceID: String, operationID: String,
        errorCode: String, recordedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([
            runID, ownerInstanceID, operationID, errorCode, recordedAt,
        ])
        let vmID = try database.transaction {
            let identity = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID,
                states: [.starting, .running, .degraded, .stopping])
            try requireOperation(
                id: operationID, vmID: identity.vmID, runID: runID,
                kinds: [
                    "start", "stop", "cancel-start", "pressure-stop",
                    "execution-enforcement", "reconcile",
                ],
                states: [.pending, .running])
            try database.execute(
                "UPDATE vms SET observed_state='TerminationUnknown' WHERE id=?;",
                [.text(identity.vmID)])
            try database.execute(
                """
                UPDATE cleanup_intents SET state='waiting_termination',
                    checkpoint='termination-unknown',last_error=?,retry_after=NULL,
                    attempt_count=0
                WHERE vm_id=? AND state IN ('armed','waiting_termination');
                """, [.text(errorCode), .text(identity.vmID)])
            try finishOperation(
                id: operationID, state: .failed,
                checkpoint: "termination-unknown", errorCode: errorCode,
                completedAt: recordedAt)
            return identity.vmID
        }
        return try vmSnapshot(id: vmID)
    }

    @_spi(Testing) public func beginRun(_ request: RunCreation) throws -> RunSnapshot {
        try beginRun(request, admission: nil)
    }

    public func beginAdmittedRun(
        _ request: RunCreation, capacity: AdmissionCapacity
    ) throws -> RunSnapshot {
        try beginRun(request, admission: capacity)
    }

    private func beginRun(
        _ request: RunCreation, admission: AdmissionCapacity?
    ) throws -> RunSnapshot {
        try database.transaction {
            guard let vm = try database.rows(
                "SELECT current_spec_generation,observed_state,mode FROM vms WHERE id=? AND deleted_at IS NULL;",
                [.text(request.vmID)]).first else {
                throw StateStoreError.notFound("vm \(request.vmID)")
            }
            // A confirmed-failed persistent VM starts again (C09E) once every
            // earlier run is confirmed terminated and owns nothing; the new
            // run repeats admission and grant revalidation. TerminationUnknown
            // never qualifies.
            let failedPersistent = vm.text("observed_state") == VMObservedState.failed.rawValue
                && vm.text("mode") != VMMode.job.rawValue
            let restartable = try failedPersistent
                && releasedFailedRunOwnership(vmID: request.vmID)
            guard vm.text("observed_state") == VMObservedState.stopped.rawValue || restartable,
                  let generation = vm.integer("current_spec_generation") else {
                throw StateStoreError.invalidInput("VM must be stopped before start")
            }
            if let admission {
                try validateCapacity(admission)
                let guest = try reservationBytes(request.reservations, kind: .guestMemory)
                let overhead = try reservationBytes(request.reservations, kind: .hostOverhead)
                let growth = try reservationBytes(request.reservations, kind: .diskGrowth)
                guard guest > 0, overhead > 0 else {
                    throw StateStoreError.invalidInput(
                        "admitted run requires guest-memory and host-overhead reservations")
                }
                let requestedMemory = try checkedAdd(guest, overhead)
                let liveMemory = try database.scalarInt(
                    """
                    SELECT coalesce(sum(bytes),0) FROM reservations
                    WHERE released_at IS NULL AND kind IN ('guest_memory','host_overhead');
                    """)
                let memoryLimit = admission.physicalMemoryBytes - admission.memoryReserveBytes
                let memoryAvailable = max(0, memoryLimit - liveMemory)
                guard requestedMemory <= memoryAvailable else {
                    throw StateStoreError.insufficientMemory(
                        requested: requestedMemory, available: memoryAvailable)
                }

                let liveDisk = try database.scalarInt(
                    """
                    SELECT coalesce(sum(bytes),0) FROM reservations
                    WHERE released_at IS NULL AND kind IN ('preparation','disk_growth');
                    """)
                let diskLimit = admission.filesystemAvailableBytes - admission.diskReserveBytes
                let diskAvailable = max(0, diskLimit - liveDisk)
                guard growth <= diskAvailable else {
                    throw StateStoreError.insufficientDisk(
                        requested: growth, available: diskAvailable)
                }
            }
            try database.execute(
                """
                INSERT INTO runs
                  (id,vm_id,boot_spec_generation,applied_network_spec_generation,
                   owner_instance_id,owner_pid,owner_start_identity,started_at)
                VALUES (?,?,?,?,?,?,?,?);
                """, [.text(request.id), .text(request.vmID), .integer(generation),
                       .integer(generation), .text(request.ownerInstanceID),
                       request.ownerPID.map { .integer(Int64($0)) } ?? .null,
                       optional(request.ownerStartIdentity), .text(request.createdAt)])
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,created_at)
                VALUES (?,?,?,'start','running','run-recorded',?);
                """, [.text(request.operationID), .text(request.vmID), .text(request.id),
                       .text(request.createdAt)])
            for lease in request.leases {
                try database.execute(
                    """
                    INSERT INTO leases
                      (id,disk_id,run_id,owner_instance_id,acquired_at)
                    VALUES (?,?,?,?,?);
                    """, [.text(lease.id), .text(lease.diskID), .text(request.id),
                           .text(request.ownerInstanceID), .text(request.createdAt)])
            }
            for reservation in request.reservations {
                guard reservation.bytes >= 0 else {
                    throw StateStoreError.invalidInput("reservation bytes must be nonnegative")
                }
                try database.execute(
                    """
                    INSERT INTO reservations
                      (id,vm_id,run_id,kind,bytes)
                    VALUES (?,?,?,?,?);
                    """, [.text(reservation.id), .text(request.vmID), .text(request.id),
                           .text(reservation.kind.rawValue), .integer(reservation.bytes)])
            }
            try database.execute(
                "UPDATE vms SET observed_state='Starting' WHERE id=?;", [.text(request.vmID)])
        }
        return try runSnapshot(id: request.id)
    }

    public func reservePreparation(
        _ request: PreparationReservationRequest
    ) throws -> ResourceReservationSnapshot {
        try requireNonempty([request.id, request.operationID])
        guard request.bytes >= 0 else {
            throw StateStoreError.invalidInput("preparation bytes must be nonnegative")
        }
        try validateCapacity(request.capacity)
        try database.transaction {
            if let existing = try database.rows(
                "SELECT vm_id,operation_id,kind,bytes FROM reservations WHERE id=?;",
                [.text(request.id)]).first {
                guard existing.text("vm_id") == request.vmID,
                      existing.text("operation_id") == request.operationID,
                      existing.text("kind") == ReservationKind.preparation.rawValue,
                      existing.integer("bytes") == request.bytes else {
                    throw StateStoreError.constraint("reservation identity conflict")
                }
                return
            }
            guard let operation = try database.rows(
                "SELECT vm_id,state FROM operations WHERE id=?;",
                [.text(request.operationID)]).first,
                  operation.text("state") == OperationState.running.rawValue,
                  operation.text("vm_id") == request.vmID else {
                throw StateStoreError.invalidInput("preparation operation must be running")
            }
            let liveDisk = try database.scalarInt(
                """
                SELECT coalesce(sum(bytes),0) FROM reservations
                WHERE released_at IS NULL AND kind IN ('preparation','disk_growth');
                """)
            let diskLimit = request.capacity.filesystemAvailableBytes
                - request.capacity.diskReserveBytes
            let diskAvailable = max(0, diskLimit - liveDisk)
            guard request.bytes <= diskAvailable else {
                throw StateStoreError.insufficientDisk(
                    requested: request.bytes, available: diskAvailable)
            }
            try database.execute(
                """
                INSERT INTO reservations(id,vm_id,operation_id,kind,bytes)
                VALUES (?,?,?,'preparation',?);
                """, [.text(request.id), optional(request.vmID),
                         .text(request.operationID), .integer(request.bytes)])
        }
        return try resourceReservations()
    }

    @discardableResult
    public func releaseOperationReservations(
        operationID: String, releasedAt: String
    ) throws -> Int32 {
        try requireNonempty([operationID, releasedAt])
        return try database.execute(
            """
            UPDATE reservations SET released_at=?
            WHERE operation_id=? AND released_at IS NULL
              AND kind IN ('preparation','disk_growth');
            """, [.text(releasedAt), .text(operationID)])
    }

    public func resourceReservations() throws -> ResourceReservationSnapshot {
        let totalRows = try database.rows(
            """
            SELECT kind,coalesce(sum(bytes),0) bytes FROM reservations
            WHERE released_at IS NULL GROUP BY kind;
            """)
        var totals: [String: Int64] = [:]
        for row in totalRows {
            if let kind = row.text("kind"), let bytes = row.integer("bytes") {
                totals[kind] = bytes
            }
        }
        let runRows = try database.rows(
            """
            SELECT r.id run_id,r.vm_id,v.mode,r.started_at,
              coalesce(sum(CASE WHEN x.kind='guest_memory' THEN x.bytes ELSE 0 END),0) guest_memory,
              coalesce(sum(CASE WHEN x.kind='host_overhead' THEN x.bytes ELSE 0 END),0) host_overhead,
              coalesce(sum(CASE WHEN x.kind='disk_growth' THEN x.bytes ELSE 0 END),0) disk_growth
            FROM runs r JOIN vms v ON v.id=r.vm_id
            JOIN reservations x ON x.run_id=r.id AND x.released_at IS NULL
            WHERE r.termination_confirmed_at IS NULL
            GROUP BY r.id,r.vm_id,v.mode,r.started_at ORDER BY r.started_at,r.id;
            """)
        let runs = try runRows.map { row -> LiveRunReservation in
            guard let runID = row.text("run_id"), let vmID = row.text("vm_id"),
                  let modeText = row.text("mode"), let mode = VMMode(rawValue: modeText),
                  let startedAt = row.text("started_at"),
                  let guest = row.integer("guest_memory"),
                  let overhead = row.integer("host_overhead"),
                  let growth = row.integer("disk_growth") else {
                throw StateStoreError.invalidInput("invalid reservation row")
            }
            return LiveRunReservation(
                runID: runID, vmID: vmID, mode: mode, startedAt: startedAt,
                guestMemoryBytes: guest, hostOverheadBytes: overhead,
                diskGrowthBytes: growth)
        }
        return ResourceReservationSnapshot(
            guestMemoryBytes: totals[ReservationKind.guestMemory.rawValue] ?? 0,
            hostOverheadBytes: totals[ReservationKind.hostOverhead.rawValue] ?? 0,
            preparationBytes: totals[ReservationKind.preparation.rawValue] ?? 0,
            diskGrowthBytes: totals[ReservationKind.diskGrowth.rawValue] ?? 0,
            runs: runs)
    }

    public func advanceOperation(
        id: String, state: OperationState, checkpoint: String,
        resultJSON: Data? = nil, errorCode: String? = nil, completedAt: String? = nil,
        idempotencyExpiresAt: String? = nil
    ) throws {
        let terminal = [.succeeded, .failed, .cancelled].contains(state)
        guard terminal == (completedAt != nil) else {
            throw StateStoreError.invalidInput(
                terminal ? "terminal operation requires completedAt"
                         : "nonterminal operation cannot have completedAt")
        }
        let result = try resultJSON.map(CanonicalJSON.objectString)
        try database.transaction {
            guard let currentRaw = try database.rows(
                "SELECT state FROM operations WHERE id=?;", [.text(id)]).first?.text("state"),
                  let current = OperationState(rawValue: currentRaw) else {
                throw StateStoreError.notFound("operation \(id)")
            }
            let currentTerminal = [.succeeded, .failed, .cancelled].contains(current)
            guard !currentTerminal else {
                throw StateStoreError.invalidInput("terminal operation is immutable")
            }
            let keyCount = try database.scalarInt(
                "SELECT count(*) FROM idempotency_keys WHERE operation_id=?;", [.text(id)])
            if terminal && keyCount > 0 && idempotencyExpiresAt == nil {
                throw StateStoreError.invalidInput(
                    "terminal idempotent operation requires retention expiry")
            }
            if !terminal && idempotencyExpiresAt != nil {
                throw StateStoreError.invalidInput(
                    "nonterminal operation cannot set idempotency expiry")
            }
            try database.execute(
                """
                UPDATE operations
                SET state=?,checkpoint=?,result_json=coalesce(?,result_json),
                    error_code=?,completed_at=?
                WHERE id=?;
                """, [.text(state.rawValue), .text(checkpoint), optional(result),
                       optional(errorCode), optional(completedAt), .text(id)])
            if let idempotencyExpiresAt {
                try database.execute(
                    "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                    [.text(idempotencyExpiresAt), .text(id)])
            }
        }
    }

    public func acceptOperation(
        _ request: OperationAcceptance
    ) throws -> OperationAcceptanceResult {
        try requireNonempty([request.id, request.kind, request.createdAt])
        let hasAnyIdempotency = request.idempotencyScope != nil
            || request.idempotencyKey != nil || request.requestDigest != nil
        let hasAllIdempotency = request.idempotencyScope != nil
            && request.idempotencyKey != nil && request.requestDigest != nil
        guard !hasAnyIdempotency || hasAllIdempotency else {
            throw StateStoreError.invalidInput("incomplete idempotency identity")
        }
        if let key = request.idempotencyKey {
            guard !key.isEmpty && key.utf8.count <= 255 else {
                throw StateStoreError.invalidInput("idempotency key length")
            }
        }
        let result = try request.resultJSON.map(CanonicalJSON.objectString)
        return try database.transaction {
            // Admission is also a retention boundary: terminal keys cease to
            // match once their 24-hour expiry has passed. Pending keys have a
            // NULL expiry and are never removed here.
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(request.createdAt)])
            if let scope = request.idempotencyScope,
               let key = request.idempotencyKey,
               let digest = request.requestDigest,
               let existing = try database.rows(
                    """
                    SELECT request_digest,operation_id FROM idempotency_keys
                    WHERE scope=? AND key=?;
                    """, [.text(scope), .text(key)]).first {
                guard existing.text("request_digest") == digest else {
                    throw StateStoreError.idempotencyConflict
                }
                guard let operationID = existing.text("operation_id") else {
                    throw StateStoreError.sqlite(code: 20, message: "idempotency operation missing")
                }
                return OperationAcceptanceResult(
                    operation: try operationSnapshot(id: operationID), replayed: true)
            }
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,result_json,created_at)
                VALUES (?,?,?,?,'pending','accepted',?,?);
                """, [.text(request.id), optional(request.vmID), optional(request.runID),
                       .text(request.kind), optional(result), .text(request.createdAt)])
            if let scope = request.idempotencyScope,
               let key = request.idempotencyKey,
               let digest = request.requestDigest {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys
                      (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(digest), .text(request.id)])
            }
            return OperationAcceptanceResult(
                operation: try operationSnapshot(id: request.id), replayed: false)
        }
    }

    public func acceptJob(_ request: JobAcceptance) throws -> JobAcceptanceResult {
        let identity = request.identity
        try requireNonempty([
            identity.operationID, identity.vmID, identity.runID,
            identity.createOperationID, identity.startOperationID,
            identity.executionID, identity.executionOperationID,
            identity.writableDiskID, request.requestDigest, request.createdAt,
        ])
        guard (request.idempotencyScope == nil) == (request.idempotencyKey == nil) else {
            throw StateStoreError.invalidInput("incomplete job idempotency identity")
        }
        if let key = request.idempotencyKey {
            guard !key.isEmpty, key.utf8.count <= 255 else {
                throw StateStoreError.invalidInput("idempotency key length")
            }
        }
        let canonicalSpec = try CanonicalJSON.objectString(request.canonicalSpec)
        let result = try CanonicalJSON.objectString(request.resultJSON)
        let accepted = try database.transaction {
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(request.createdAt)])
            if let scope = request.idempotencyScope, let key = request.idempotencyKey,
               let existing = try database.rows(
                """
                SELECT request_digest,operation_id FROM idempotency_keys
                WHERE scope=? AND key=?;
                """, [.text(scope), .text(key)]).first {
                guard existing.text("request_digest") == request.requestDigest,
                      let operationID = existing.text("operation_id") else {
                    throw StateStoreError.idempotencyConflict
                }
                let operation = try operationSnapshot(id: operationID)
                guard operation.kind == "job.run" else {
                    throw StateStoreError.idempotencyConflict
                }
                return JobAcceptanceResult(
                    intent: try jobIntentSnapshot(operationID: operationID),
                    operation: operation, replayed: true)
            }
            try database.execute(
                """
                INSERT INTO operations
                  (id,kind,state,checkpoint,result_json,created_at)
                VALUES (?,'job.run','pending','accepted',?,?);
                """, [.text(identity.operationID), .text(result), .text(request.createdAt)])
            try database.execute(
                """
                INSERT INTO job_intents
                  (operation_id,vm_id,run_id,create_operation_id,start_operation_id,
                   execution_id,execution_operation_id,writable_disk_id,
                   canonical_spec_json,request_digest,state,checkpoint,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,'accepted','accepted',?,?);
                """, [
                    .text(identity.operationID), .text(identity.vmID), .text(identity.runID),
                    .text(identity.createOperationID), .text(identity.startOperationID),
                    .text(identity.executionID), .text(identity.executionOperationID),
                    .text(identity.writableDiskID), .text(canonicalSpec),
                    .text(request.requestDigest), .text(request.createdAt),
                    .text(request.createdAt),
                ])
            if let scope = request.idempotencyScope, let key = request.idempotencyKey {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys
                      (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(request.requestDigest),
                           .text(identity.operationID)])
            }
            crashIfRequested(.afterJobAcceptanceRowsBeforeCommit)
            return JobAcceptanceResult(
                intent: try jobIntentSnapshot(operationID: identity.operationID),
                operation: try operationSnapshot(id: identity.operationID), replayed: false)
        }
        crashIfRequested(.afterJobAcceptanceCommit)
        return accepted
    }

    public func jobIntent(operationID: String) throws -> JobIntentSnapshot {
        try requireNonempty([operationID])
        return try jobIntentSnapshot(operationID: operationID)
    }

    public func jobIntent(runID: String) throws -> JobIntentSnapshot? {
        try requireNonempty([runID])
        guard let operationID = try database.rows(
            "SELECT operation_id FROM job_intents WHERE run_id=?;",
            [.text(runID)]).first?.text("operation_id") else { return nil }
        return try jobIntentSnapshot(operationID: operationID)
    }

    /// C32: the job whose primary has this execution ID, before or after
    /// the execution row exists.
    public func jobIntent(executionID: String) throws -> JobIntentSnapshot? {
        try requireNonempty([executionID])
        guard let operationID = try database.rows(
            "SELECT operation_id FROM job_intents WHERE execution_id=?;",
            [.text(executionID)]).first?.text("operation_id") else { return nil }
        return try jobIntentSnapshot(operationID: operationID)
    }

    public func pendingJobIntents() throws -> [JobIntentSnapshot] {
        try database.rows(
            """
            SELECT operation_id FROM job_intents WHERE state<>'done'
            ORDER BY COALESCE(retry_after,''),created_at,operation_id;
            """).map { row in
                guard let id = row.text("operation_id") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid job intent row")
                }
                return try jobIntentSnapshot(operationID: id)
            }
    }

    public func recordJobProgress(
        operationID: String, checkpoint: String, resultJSON: Data,
        updatedAt: String
    ) throws -> JobIntentSnapshot {
        try requireNonempty([operationID, checkpoint, updatedAt])
        let result = try CanonicalJSON.objectString(resultJSON)
        try database.transaction {
            guard try database.execute(
                """
                UPDATE job_intents SET state='running',checkpoint=?,retry_after=NULL,
                    last_error=NULL,attempt_count=0,updated_at=?
                WHERE operation_id=? AND state IN ('accepted','running');
                """, [.text(checkpoint), .text(updatedAt), .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job is terminal")
            }
            guard try database.execute(
                """
                UPDATE operations SET state='running',checkpoint=?,result_json=?,error_code=NULL
                WHERE id=? AND kind='job.run' AND state IN ('pending','running');
                """, [.text(checkpoint), .text(result), .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job operation is terminal")
            }
        }
        return try jobIntentSnapshot(operationID: operationID)
    }

    public func recordJobRetry(
        operationID: String, checkpoint: String, retryAfter: String,
        errorCode: String, resultJSON: Data, updatedAt: String
    ) throws -> JobIntentSnapshot {
        try requireNonempty([
            operationID, checkpoint, retryAfter, errorCode, updatedAt,
        ])
        try validateFixedCode(errorCode)
        let result = try CanonicalJSON.objectString(resultJSON)
        try database.transaction {
            guard try database.execute(
                """
                UPDATE job_intents SET state='running',checkpoint=?,retry_after=?,
                    last_error=?,attempt_count=attempt_count+1,updated_at=?
                WHERE operation_id=? AND state IN ('accepted','running');
                """, [.text(checkpoint), .text(retryAfter), .text(errorCode),
                       .text(updatedAt), .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job is terminal")
            }
            guard try database.execute(
                """
                UPDATE operations SET state='running',checkpoint=?,result_json=?,error_code=?
                WHERE id=? AND kind='job.run' AND state IN ('pending','running');
                """, [.text(checkpoint), .text(result), .text(errorCode),
                       .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job operation is terminal")
            }
        }
        return try jobIntentSnapshot(operationID: operationID)
    }

    public func completeJob(
        operationID: String, state: OperationState, checkpoint: String,
        resultJSON: Data, errorCode: String?, completedAt: String,
        idempotencyExpiresAt: String
    ) throws -> JobIntentSnapshot {
        try requireNonempty([
            operationID, checkpoint, completedAt, idempotencyExpiresAt,
        ])
        guard [.succeeded, .failed, .cancelled].contains(state),
              (state == .failed) == (errorCode != nil) else {
            throw StateStoreError.invalidInput("invalid terminal job outcome")
        }
        if let errorCode { try validateFixedCode(errorCode) }
        let result = try CanonicalJSON.objectString(resultJSON)
        try database.transaction {
            let operation = try operationSnapshot(id: operationID)
            guard operation.kind == "job.run" else {
                throw StateStoreError.invalidInput("operation is not a job")
            }
            if [.succeeded, .failed, .cancelled].contains(operation.state) {
                let intent = try jobIntentSnapshot(operationID: operationID)
                guard intent.state == "done" else {
                    throw StateStoreError.invalidState("terminal job intent mismatch")
                }
                return
            }
            guard try database.execute(
                """
                UPDATE job_intents SET state='done',checkpoint=?,retry_after=NULL,
                    last_error=?,attempt_count=0,updated_at=?
                WHERE operation_id=? AND state IN ('accepted','running');
                """, [.text(checkpoint), optional(errorCode), .text(completedAt),
                       .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job intent is terminal")
            }
            guard try database.execute(
                """
                UPDATE operations SET state=?,checkpoint=?,result_json=?,error_code=?,
                    completed_at=? WHERE id=? AND kind='job.run'
                    AND state IN ('pending','running');
                """, [.text(state.rawValue), .text(checkpoint), .text(result),
                       optional(errorCode), .text(completedAt), .text(operationID)]) == 1 else {
                throw StateStoreError.invalidState("job operation is terminal")
            }
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(idempotencyExpiresAt), .text(operationID)])
        }
        return try jobIntentSnapshot(operationID: operationID)
    }

    public func requestOperationCancellation(id: String) throws -> OperationCancellationResult {
        try database.transaction {
            let before = try operationSnapshot(id: id)
            let terminal = [OperationState.succeeded, .failed, .cancelled].contains(before.state)
            if terminal {
                return OperationCancellationResult(
                    operation: before, cancellationAccepted: false)
            }
            try database.execute(
                "UPDATE operations SET cancel_requested=1 WHERE id=?;", [.text(id)])
            return OperationCancellationResult(
                operation: try operationSnapshot(id: id), cancellationAccepted: true)
        }
    }

    @discardableResult
    public func pruneExpiredIdempotencyKeys(at timestamp: String) throws -> Int32 {
        try database.execute(
            "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
            [.text(timestamp)])
    }

    public func idempotencyKeyCount() throws -> Int64 {
        try database.scalarInt("SELECT count(*) FROM idempotency_keys;")
    }

    public func recordArtifact(_ artifact: ArtifactRecord) throws {
        try requireNonempty([
            artifact.digest, artifact.kind, artifact.relativePath, artifact.verifiedAt,
        ])
        guard artifact.logicalBytes >= 0 else {
            throw StateStoreError.invalidInput("artifact bytes must be nonnegative")
        }
        try database.transaction {
            if let existing = try database.rows(
                """
                SELECT kind,relative_path,logical_bytes,verified_at
                FROM artifacts WHERE digest=?;
                """, [.text(artifact.digest)]).first {
                guard existing.text("kind") == artifact.kind,
                      existing.text("relative_path") == artifact.relativePath,
                      existing.integer("logical_bytes") == artifact.logicalBytes else {
                    throw StateStoreError.constraint("artifact identity conflict")
                }
                return
            }
            try database.execute(
                """
                INSERT INTO artifacts
                  (digest,kind,relative_path,logical_bytes,verified_at)
                VALUES (?,?,?,?,?);
                """, [.text(artifact.digest), .text(artifact.kind),
                       .text(artifact.relativePath), .integer(artifact.logicalBytes),
                       .text(artifact.verifiedAt)])
        }
    }

    public func artifact(digest: String) throws -> ArtifactRecord {
        guard let row = try database.rows(
            """
            SELECT digest,kind,relative_path,logical_bytes,verified_at
            FROM artifacts WHERE digest=?;
            """, [.text(digest)]).first else {
            throw StateStoreError.notFound("artifact \(digest)")
        }
        return try artifactRecord(row)
    }

    public func artifacts(kind: String? = nil) throws -> [ArtifactRecord] {
        let rows: [[String: SQLiteValue]]
        if let kind {
            rows = try database.rows(
                """
                SELECT digest,kind,relative_path,logical_bytes,verified_at
                FROM artifacts WHERE kind=? ORDER BY digest;
                """, [.text(kind)])
        } else {
            rows = try database.rows(
                """
                SELECT digest,kind,relative_path,logical_bytes,verified_at
                FROM artifacts ORDER BY digest;
                """)
        }
        return try rows.map(artifactRecord)
    }

    public func artifactReferences(
        ownerKind: ArtifactOwnerKind, ownerID: String
    ) throws -> [ArtifactRecord] {
        try requireNonempty([ownerID])
        return try database.rows(
            """
            SELECT a.digest,a.kind,a.relative_path,a.logical_bytes,a.verified_at
            FROM artifact_refs r JOIN artifacts a ON a.digest=r.digest
            WHERE r.owner_kind=? AND r.owner_id=? ORDER BY a.digest;
            """, [.text(ownerKind.rawValue), .text(ownerID)]).map(artifactRecord)
    }

    public func addArtifactReference(
        digest: String, ownerKind: ArtifactOwnerKind, ownerID: String
    ) throws {
        try requireNonempty([digest, ownerID])
        do {
            try database.execute(
                """
                INSERT OR IGNORE INTO artifact_refs(digest,owner_kind,owner_id)
                VALUES (?,?,?);
                """, [.text(digest), .text(ownerKind.rawValue), .text(ownerID)])
        } catch StateStoreError.constraint {
            throw StateStoreError.notFound("artifact \(digest)")
        }
    }

    @discardableResult
    public func removeArtifactReference(
        digest: String, ownerKind: ArtifactOwnerKind, ownerID: String
    ) throws -> Int32 {
        try database.execute(
            "DELETE FROM artifact_refs WHERE digest=? AND owner_kind=? AND owner_id=?;",
            [.text(digest), .text(ownerKind.rawValue), .text(ownerID)])
    }

    @discardableResult
    public func removeArtifactReferences(
        ownerKind: ArtifactOwnerKind, ownerID: String
    ) throws -> Int32 {
        try requireNonempty([ownerID])
        return try database.execute(
            "DELETE FROM artifact_refs WHERE owner_kind=? AND owner_id=?;",
            [.text(ownerKind.rawValue), .text(ownerID)])
    }

    /// C51 (#433): an artifact reference protects its artifact, except one
    /// held by an operation that has ended. A successful `image.pull` and a
    /// failed `vm.create` never release theirs, so without this their images
    /// could never be pruned. A reference whose operation row is missing still
    /// protects (operations are never deleted, so that would be damage).
    static let protectingReference = """
        NOT (r.owner_kind='operation' AND EXISTS (
            SELECT 1 FROM operations o WHERE o.id=r.owner_id
              AND o.state IN ('succeeded','failed','cancelled')))
        """

    public func protectedArtifactDigests() throws -> Set<String> {
        let rows = try database.rows(
            """
            SELECT r.digest FROM artifact_refs r WHERE \(Self.protectingReference)
            UNION
            SELECT s.image_digest FROM vm_specs s
            JOIN vms v ON v.id=s.vm_id WHERE v.deleted_at IS NULL
            UNION
            SELECT s.runtime_digest FROM vm_specs s
            JOIN vms v ON v.id=s.vm_id WHERE v.deleted_at IS NULL;
            """)
        return Set(rows.compactMap { $0.text("digest") })
    }

    @discardableResult
    public func deleteArtifactIfUnreferenced(digest: String) throws -> Bool {
        try database.transaction {
            let referenced = try database.scalarInt(
                "SELECT count(*) FROM artifact_refs r WHERE r.digest=? AND \(Self.protectingReference);",
                [.text(digest)])
            let specified = try database.scalarInt(
                """
                SELECT count(*) FROM vm_specs s JOIN vms v ON v.id=s.vm_id
                WHERE v.deleted_at IS NULL AND (s.image_digest=? OR s.runtime_digest=?);
                """, [.text(digest), .text(digest)])
            guard referenced == 0, specified == 0 else { return false }
            // C51: what is left are ended operations' references; they go
            // with the artifact, in the same transaction.
            try database.execute("DELETE FROM artifact_refs WHERE digest=?;", [.text(digest)])
            return try database.execute("DELETE FROM artifacts WHERE digest=?;", [.text(digest)]) > 0
        }
    }

    public func updateCleanupIntent(
        vmID: String, state: String, checkpoint: String,
        retryAfter: String? = nil, lastError: String? = nil
    ) throws {
        let states = ["armed", "waiting_termination", "removing", "done"]
        guard let requested = states.firstIndex(of: state) else {
            throw StateStoreError.invalidInput("cleanup state")
        }
        try database.transaction {
            guard let currentState = try database.rows(
                "SELECT state FROM cleanup_intents WHERE vm_id=?;", [.text(vmID)])
                .first?.text("state"), let current = states.firstIndex(of: currentState) else {
                throw StateStoreError.notFound("cleanup \(vmID)")
            }
            guard requested == current || requested == current + 1 else {
                throw StateStoreError.invalidInput("cleanup transition \(currentState) -> \(state)")
            }
            try database.execute(
                """
                UPDATE cleanup_intents
                SET state=?,checkpoint=?,retry_after=?,last_error=? WHERE vm_id=?;
                """, [.text(state), .text(checkpoint), optional(retryAfter),
                       optional(lastError), .text(vmID)])
        }
    }

    public func pendingCleanupIntents() throws -> [CleanupIntentSnapshot] {
        try database.rows(
            """
            SELECT vm_id FROM cleanup_intents
            WHERE state IN ('waiting_termination','removing')
            ORDER BY COALESCE(retry_after,''),vm_id;
            """).map { row in
                guard let vmID = row.text("vm_id"),
                      let intent = try cleanupIntent(vmID: vmID) else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid cleanup row")
                }
                return intent
            }
    }

    public func markCleanupRemovingIfTerminated(
        vmID: String, checkpoint: String
    ) throws -> CleanupIntentSnapshot {
        try requireNonempty([vmID, checkpoint])
        try database.transaction {
            guard try database.scalarInt(
                "SELECT count(*) FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL;",
                [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("unterminated run blocks cleanup")
            }
            guard let intent = try cleanupIntent(vmID: vmID),
                  ["waiting_termination", "removing"].contains(intent.state) else {
                throw StateStoreError.invalidState("cleanup is not termination-ready")
            }
            if intent.state == "waiting_termination" {
                try database.execute(
                    """
                    UPDATE cleanup_intents SET state='removing',checkpoint=?,
                        retry_after=NULL,last_error=NULL,attempt_count=0 WHERE vm_id=?;
                    """, [.text(checkpoint), .text(vmID)])
            }
            try database.execute(
                """
                UPDATE vms SET observed_state='Deleting'
                WHERE id=? AND observed_state<>'Deleted';
                """, [.text(vmID)])
        }
        guard let result = try cleanupIntent(vmID: vmID) else {
            throw StateStoreError.notFound("cleanup \(vmID)")
        }
        return result
    }

    @discardableResult
    public func releaseOperationReservationsForCleanup(
        vmID: String, releasedAt: String
    ) throws -> Int32 {
        try requireNonempty([vmID, releasedAt])
        return try database.transaction {
            guard try database.scalarInt(
                "SELECT count(*) FROM cleanup_intents WHERE vm_id=? AND state='removing';",
                [.text(vmID)]) == 1,
                  try database.scalarInt(
                    "SELECT count(*) FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL;",
                    [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("cleanup resources remain termination-gated")
            }
            return try database.execute(
                """
                UPDATE reservations SET released_at=?
                WHERE vm_id=? AND operation_id IS NOT NULL AND released_at IS NULL;
                """, [.text(releasedAt), .text(vmID)])
        }
    }

    @discardableResult
    public func detachVolumeAttachmentsForCleanup(vmID: String) throws -> Int32 {
        try requireNonempty([vmID])
        return try database.transaction {
            guard try database.scalarInt(
                "SELECT count(*) FROM cleanup_intents WHERE vm_id=? AND state='removing';",
                [.text(vmID)]) == 1,
                  try database.scalarInt(
                    "SELECT count(*) FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL;",
                    [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("cleanup attachments remain termination-gated")
            }
            return try database.execute(
                """
                DELETE FROM disk_attachments WHERE vm_id=? AND disk_id IN
                  (SELECT id FROM disks WHERE kind='volume');
                """, [.text(vmID)])
        }
    }

    public func recordCleanupCheckpoint(vmID: String, checkpoint: String) throws {
        try requireNonempty([vmID, checkpoint])
        let order = [
            "deletion-recorded", "operation-reservations-released",
            "attachments-detached", "writable-disks-deleted",
        ]
        guard let requested = order.firstIndex(of: checkpoint),
              let row = try database.rows(
                "SELECT state,checkpoint FROM cleanup_intents WHERE vm_id=?;",
                [.text(vmID)]).first,
              row.text("state") == "removing", let currentValue = row.text("checkpoint") else {
            throw StateStoreError.invalidState("cleanup is not removing")
        }
        let current = order.firstIndex(of: currentValue) ?? 0
        guard requested >= current, requested <= current + 1 else {
            throw StateStoreError.invalidInput("cleanup checkpoint transition")
        }
        if requested == current, currentValue == checkpoint { return }
        guard try database.execute(
            """
            UPDATE cleanup_intents SET checkpoint=?,retry_after=NULL,last_error=NULL,
                attempt_count=0 WHERE vm_id=? AND state='removing' AND checkpoint=?;
            """, [.text(checkpoint), .text(vmID), .text(currentValue)]) == 1 else {
            throw StateStoreError.busy
        }
    }

    public func recordCleanupFailure(
        vmID: String, checkpoint: String, retryAfter: String, errorCode: String
    ) throws -> CleanupIntentSnapshot {
        try requireNonempty([vmID, checkpoint, retryAfter, errorCode])
        guard errorCode.utf8.count <= 64,
              errorCode.utf8.allSatisfy({
                  ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 95
              }) else {
            throw StateStoreError.invalidInput("cleanup error code")
        }
        guard try database.execute(
            """
            UPDATE cleanup_intents SET checkpoint=?,retry_after=?,last_error=?,
                attempt_count=attempt_count+1
            WHERE vm_id=? AND state IN ('waiting_termination','removing');
            """, [.text(checkpoint), .text(retryAfter), .text(errorCode),
                   .text(vmID)]) == 1 else {
            throw StateStoreError.invalidState("cleanup is not retryable")
        }
        guard let result = try cleanupIntent(vmID: vmID) else {
            throw StateStoreError.notFound("cleanup \(vmID)")
        }
        return result
    }

    public func discardUnmaterializedWritableDisk(
        id: String, preparationOperationID: String, completedAt: String
    ) throws -> DiskSnapshot {
        try requireNonempty([id, preparationOperationID, completedAt])
        try database.transaction {
            guard let row = try database.rows(
                "SELECT kind,state,file_identity FROM disks WHERE id=?;", [.text(id)]).first,
                  row.text("kind") == DiskKind.writable.rawValue,
                  row.text("state") == DiskState.preparing.rawValue,
                  row.text("file_identity") == nil,
                  try database.scalarInt(
                    """
                    SELECT count(*) FROM leases WHERE disk_id=? AND operation_id=?
                      AND released_at IS NULL;
                    """, [.text(id), .text(preparationOperationID)]) == 1 else {
                throw StateStoreError.invalidState("writable preparation cannot be discarded")
            }
            try database.execute(
                "UPDATE disks SET state='deleted' WHERE id=?;", [.text(id)])
            try database.execute(
                """
                UPDATE leases SET released_at=? WHERE disk_id=? AND operation_id=?
                  AND released_at IS NULL;
                """, [.text(completedAt), .text(id), .text(preparationOperationID)])
        }
        return try disk(id: id)
    }

    @discardableResult
    /// C21: the metadata of a run's latest ingested worker event of a type.
    public func latestWorkerEventMetadata(runID: String, type: String) throws -> String? {
        try database.rows(
            "SELECT metadata_json FROM worker_events WHERE run_id=? AND type=? ORDER BY sequence DESC LIMIT 1;",
            [.text(runID), .text(type)]).first?.text("metadata_json")
    }

    public func ingestWorkerEvents(runID: String, events: [WorkerEventInput]) throws -> Int64 {
        let canonical = try events.map { event in
            (event, try CanonicalJSON.objectString(event.metadata))
        }
        var recordedResult = false
        let ingested = try database.transaction {
            guard var highWater = try database.rows(
                "SELECT last_ingested_sequence FROM runs WHERE id=?;", [.text(runID)])
                .first?.integer("last_ingested_sequence") else {
                throw StateStoreError.notFound("run \(runID)")
            }
            for (event, metadata) in canonical {
                guard event.sequence > 0 else {
                    throw StateStoreError.invalidInput("worker sequence must be positive")
                }
                if event.sequence <= highWater {
                    if let existing = try database.rows(
                        "SELECT type,metadata_json FROM worker_events WHERE run_id=? AND sequence=?;",
                        [.text(runID), .integer(event.sequence)]).first,
                       existing.text("type") != event.type || existing.text("metadata_json") != metadata {
                        throw StateStoreError.journalConflict(sequence: event.sequence)
                    }
                    continue
                }
                let expected = highWater + 1
                guard event.sequence == expected else {
                    throw StateStoreError.journalGap(expected: expected, found: event.sequence)
                }
                try database.execute(
                    """
                    INSERT INTO worker_events (run_id,sequence,type,metadata_json,received_at)
                    VALUES (?,?,?,?,?);
                    """, [.text(runID), .integer(event.sequence), .text(event.type),
                           .text(metadata), .text(event.receivedAt)])
                try applyExecutionEvent(
                    runID: runID, type: event.type, metadata: metadata,
                    receivedAt: event.receivedAt)
                if event.type == "execution-result" { recordedResult = true }
                highWater = event.sequence
            }
            try database.execute(
                "UPDATE runs SET last_ingested_sequence=? WHERE id=?;",
                [.integer(highWater), .text(runID)])
            return highWater
        }
        if recordedResult { FaultPoints.hit("exec.finished") }  // S04A1: committed
        return ingested
    }

    public func beginExecution(
        _ request: ExecutionAcceptance
    ) throws -> ExecutionAcceptanceResult {
        try requireNonempty([
            request.id, request.vmID, request.runID, request.operationID,
            request.requestDigest, request.createdAt,
        ])
        guard Self.isCanonicalUUID(request.id),
              Self.isCanonicalUUID(request.operationID) else {
            throw StateStoreError.invalidInput("execution or operation identity")
        }
        let canonical = try CanonicalJSON.objectString(request.canonicalRequest)
        let observedDigest = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
        guard request.requestDigest == observedDigest else {
            throw StateStoreError.invalidInput("execution request digest")
        }
        let hasScope = request.idempotencyScope != nil
        let hasKey = request.idempotencyKey != nil
        guard hasScope == hasKey else {
            throw StateStoreError.invalidInput("incomplete idempotency identity")
        }
        if let key = request.idempotencyKey {
            guard !key.isEmpty, key.utf8.count <= 255 else {
                throw StateStoreError.invalidInput("idempotency key length")
            }
        }
        let result = try database.transaction {
            try database.execute(
                "DELETE FROM idempotency_keys WHERE expires_at IS NOT NULL AND expires_at<=?;",
                [.text(request.createdAt)])
            if let scope = request.idempotencyScope,
               let key = request.idempotencyKey,
               let existing = try database.rows(
                    """
                    SELECT request_digest,operation_id FROM idempotency_keys
                    WHERE scope=? AND key=?;
                    """, [.text(scope), .text(key)]).first {
                guard existing.text("request_digest") == request.requestDigest,
                      let operationID = existing.text("operation_id"),
                      let row = try database.rows(
                        "SELECT id,vm_id,run_id,kind FROM executions WHERE operation_id=?;",
                        [.text(operationID)]).first,
                      row.text("vm_id") == request.vmID,
                      row.text("run_id") == request.runID,
                      row.text("kind") == request.kind.rawValue,
                      let executionID = row.text("id") else {
                    throw StateStoreError.idempotencyConflict
                }
                return ExecutionAcceptanceResult(
                    execution: try executionSnapshot(id: executionID),
                    operation: try operationSnapshot(id: operationID), replayed: true)
            }
            guard request.readyGuestChannel else {
                throw StateStoreError.invalidState("guest channel is not ready")
            }
            let allowedStates: Set<VMObservedState> = request.kind == .primary
                ? [.starting, .running, .degraded] : [.running, .degraded]
            _ = try requireLiveRun(
                runID: request.runID, vmID: request.vmID,
                states: allowedStates)
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,created_at)
                VALUES (?,?,?,'execution','pending','execution-accepted',?);
                """, [.text(request.operationID), .text(request.vmID),
                       .text(request.runID), .text(request.createdAt)])
            try database.execute(
                """
                INSERT INTO executions
                  (id,vm_id,run_id,operation_id,kind,state,deadline_at)
                VALUES (?,?,?,?,?,'pending',?);
                """, [.text(request.id), .text(request.vmID), .text(request.runID),
                       .text(request.operationID), .text(request.kind.rawValue),
                       optional(request.deadlineAt)])
            try database.execute(
                """
                INSERT INTO execution_intents
                  (execution_id,canonical_request_json,request_digest,created_at)
                VALUES (?,?,?,?);
                """, [.text(request.id), .text(canonical),
                       .text(request.requestDigest), .text(request.createdAt)])
            if let scope = request.idempotencyScope, let key = request.idempotencyKey {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys
                      (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(request.requestDigest),
                           .text(request.operationID)])
            }
            crashIfRequested(.afterExecutionAcceptanceRowsBeforeCommit)
            return ExecutionAcceptanceResult(
                execution: try executionSnapshot(id: request.id),
                operation: try operationSnapshot(id: request.operationID), replayed: false)
        }
        crashIfRequested(.afterExecutionAcceptanceCommit)
        return result
    }

    public func markExecutionRunning(
        id: String, requestDigest: String, observedAt: String
    ) throws -> ExecutionSnapshot {
        try requireNonempty([id, requestDigest, observedAt])
        return try database.transaction {
            try applyExecutionStarted(
                id: id, runID: nil, requestDigest: requestDigest,
                observedAt: observedAt)
            return try executionSnapshot(id: id)
        }
    }

    public func finishExecution(
        id: String, requestDigest: String, evidence: ExecutionResultEvidence
    ) throws -> ExecutionSnapshot {
        try requireNonempty([id, requestDigest, evidence.observedAt])
        guard evidence.reason != .lost else {
            throw StateStoreError.invalidInput(
                "lost requires confirmed run termination")
        }
        return try database.transaction {
            try applyExecutionResult(
                id: id, runID: nil, requestDigest: requestDigest,
                evidence: evidence)
            return try executionSnapshot(id: id)
        }
    }

    public func markNonterminalExecutionsLost(
        runID: String, observedAt: String, idempotencyExpiresAt: String
    ) throws -> [ExecutionSnapshot] {
        try requireNonempty([runID, observedAt, idempotencyExpiresAt])
        return try database.transaction {
            guard try database.scalarInt(
                "SELECT count(*) FROM runs WHERE id=? AND termination_confirmed_at IS NOT NULL;",
                [.text(runID)]) == 1 else {
                throw StateStoreError.invalidState("run termination is unconfirmed")
            }
            let rows = try database.rows(
                """
                SELECT e.id,i.request_digest FROM executions e
                JOIN execution_intents i ON i.execution_id=e.id
                WHERE e.run_id=? AND e.state IN ('pending','running') ORDER BY e.id;
                """, [.text(runID)])
            var snapshots: [ExecutionSnapshot] = []
            for row in rows {
                guard let id = row.text("id"), let digest = row.text("request_digest") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid execution row")
                }
                try applyExecutionResult(
                    id: id, runID: runID, requestDigest: digest,
                    evidence: ExecutionResultEvidence(
                        reason: .lost, observedAt: observedAt,
                        idempotencyExpiresAt: idempotencyExpiresAt), allowLost: true)
                snapshots.append(try executionSnapshot(id: id))
            }
            return snapshots
        }
    }

    /// C46 (#422): every execution still `pending` or `running` whose run's
    /// termination is confirmed ends `lost`, observed at that termination.
    /// Managers before C46 closed them only after a failed or pressure
    /// termination, so a normal stop left them open for good. One whose
    /// cancel or deadline is still being enforced is left to it, as at a
    /// termination. Returns the executions closed.
    public func closeExecutionsOfEndedRuns() throws -> [ExecutionSnapshot] {
        try database.transaction {
            let rows = try database.rows(
                """
                SELECT DISTINCT r.id AS run_id,r.termination_confirmed_at AS ended_at
                FROM executions e JOIN runs r ON r.id=e.run_id
                WHERE e.state IN ('pending','running')
                  AND r.termination_confirmed_at IS NOT NULL ORDER BY r.id;
                """)
            var closed: [ExecutionSnapshot] = []
            for row in rows {
                guard let runID = row.text("run_id"), let endedAt = row.text("ended_at") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid ended run row")
                }
                closed += try markOpenExecutionsLost(runID: runID, observedAt: endedAt)
            }
            return closed
        }
    }

    /// Inside a transaction, once `runID`'s termination is confirmed.
    @discardableResult
    private func markOpenExecutionsLost(
        runID: String, observedAt: String
    ) throws -> [ExecutionSnapshot] {
        let expiry = try Self.retentionExpiry(after: observedAt)
        let rows = try database.rows(
            """
            SELECT e.id,i.request_digest FROM executions e
            JOIN execution_intents i ON i.execution_id=e.id
            WHERE e.run_id=? AND e.state IN ('pending','running') ORDER BY e.id;
            """, [.text(runID)])
        var closed: [ExecutionSnapshot] = []
        for row in rows {
            guard let id = row.text("id"), let digest = row.text("request_digest") else {
                throw StateStoreError.sqlite(code: 20, message: "invalid execution loss row")
            }
            try applyExecutionResult(
                id: id, runID: runID, requestDigest: digest,
                evidence: ExecutionResultEvidence(
                    reason: .lost, observedAt: observedAt,
                    idempotencyExpiresAt: expiry), allowLost: true)
            let snapshot = try executionSnapshot(id: id)
            if snapshot.state == .failed && snapshot.reason == .lost { closed.append(snapshot) }
        }
        return closed
    }

    public func execution(id: String) throws -> ExecutionSnapshot {
        try executionSnapshot(id: id)
    }

    public func primaryExecution(runID: String) throws -> ExecutionSnapshot? {
        guard let id = try database.rows(
            "SELECT id FROM executions WHERE run_id=? AND kind='primary' LIMIT 1;",
            [.text(runID)]).first?.text("id") else { return nil }
        return try executionSnapshot(id: id)
    }

    public func executionIntent(id: String) throws -> ExecutionIntentSnapshot {
        guard let row = try database.rows(
            """
            SELECT execution_id,canonical_request_json,request_digest,created_at
            FROM execution_intents WHERE execution_id=?;
            """, [.text(id)]).first,
              let executionID = row.text("execution_id"),
              let canonical = row.text("canonical_request_json"),
              let digest = row.text("request_digest"),
              let createdAt = row.text("created_at") else {
            throw StateStoreError.notFound("execution intent \(id)")
        }
        return ExecutionIntentSnapshot(
            executionID: executionID, canonicalRequestJSON: canonical,
            requestDigest: digest, createdAt: createdAt)
    }

    public func nonterminalExecutions(runID: String) throws -> [ExecutionSnapshot] {
        try database.rows(
            "SELECT id FROM executions WHERE run_id=? AND state IN ('pending','running') ORDER BY id;",
            [.text(runID)]).map { row in
                guard let id = row.text("id") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid execution row")
                }
                return try executionSnapshot(id: id)
            }
    }

    public func nonterminalExecutionsWithDeadlines() throws -> [ExecutionSnapshot] {
        try database.rows(
            """
            SELECT id FROM executions
            WHERE state IN ('pending','running') AND deadline_at IS NOT NULL
            ORDER BY deadline_at,id;
            """).map { row in
                guard let id = row.text("id") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid execution row")
                }
                return try executionSnapshot(id: id)
            }
    }

    public func beginExecutionEnforcement(
        _ request: ExecutionEnforcementAcceptance
    ) throws -> ExecutionEnforcementAcceptanceResult {
        try requireNonempty([
            request.executionID, request.operationID, request.requestedAt,
        ])
        guard [.timedOut, .cancelled].contains(request.reason),
              Self.isCanonicalUUID(request.operationID),
              (request.idempotencyScope == nil) == (request.idempotencyKey == nil),
              (request.idempotencyKey == nil) == (request.requestDigest == nil) else {
            throw StateStoreError.invalidInput("execution enforcement identity")
        }
        return try database.transaction {
            if let existing = try enforcementSnapshot(executionID: request.executionID) {
                return ExecutionEnforcementAcceptanceResult(
                    enforcement: existing,
                    operation: try operationSnapshot(id: existing.operationID),
                    replayed: true)
            }
            if let scope = request.idempotencyScope, let key = request.idempotencyKey,
               let digest = request.requestDigest,
               let row = try database.rows(
                "SELECT request_digest,operation_id FROM idempotency_keys WHERE scope=? AND key=?;",
                [.text(scope), .text(key)]).first {
                guard row.text("request_digest") == digest,
                      let operationID = row.text("operation_id"),
                      let existing = try enforcementSnapshot(operationID: operationID),
                      existing.executionID == request.executionID else {
                    throw StateStoreError.idempotencyConflict
                }
                return ExecutionEnforcementAcceptanceResult(
                    enforcement: existing,
                    operation: try operationSnapshot(id: operationID), replayed: true)
            }
            let execution = try executionSnapshot(id: request.executionID)
            guard [.pending, .running].contains(execution.state) else {
                throw StateStoreError.invalidState("execution is terminal")
            }
            let result = try CanonicalJSON.objectString(Data(
                "{\"executionId\":\"\(request.executionID)\"}".utf8))
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,run_id,kind,state,checkpoint,result_json,created_at)
                VALUES (?,?,?,?, 'pending','accepted',?,?);
                """, [.text(request.operationID), .text(execution.vmID),
                       .text(execution.runID),
                       .text(request.reason == .cancelled
                            ? "execution-cancel" : "execution-timeout"),
                       .text(result), .text(request.requestedAt)])
            try database.execute(
                """
                INSERT INTO execution_enforcements
                  (execution_id,operation_id,reason,checkpoint,requested_at)
                VALUES (?,?,?,'accepted',?);
                """, [.text(request.executionID), .text(request.operationID),
                       .text(request.reason.rawValue), .text(request.requestedAt)])
            if let scope = request.idempotencyScope, let key = request.idempotencyKey,
               let digest = request.requestDigest {
                try database.execute(
                    """
                    INSERT INTO idempotency_keys
                      (scope,key,request_digest,operation_id,expires_at)
                    VALUES (?,?,?,?,NULL);
                    """, [.text(scope), .text(key), .text(digest),
                           .text(request.operationID)])
            }
            let enforcement = try enforcementSnapshotRequired(
                executionID: request.executionID)
            return ExecutionEnforcementAcceptanceResult(
                enforcement: enforcement,
                operation: try operationSnapshot(id: request.operationID), replayed: false)
        }
    }

    public func executionEnforcement(
        executionID: String
    ) throws -> ExecutionEnforcementSnapshot? {
        try enforcementSnapshot(executionID: executionID)
    }

    public func pendingExecutionEnforcements() throws -> [ExecutionEnforcementSnapshot] {
        try database.rows(
            """
            SELECT execution_id FROM execution_enforcements
            WHERE checkpoint<>'completed' ORDER BY requested_at,execution_id;
            """).map { row in
                guard let id = row.text("execution_id") else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid enforcement row")
                }
                return try enforcementSnapshotRequired(executionID: id)
            }
    }

    public func advanceExecutionEnforcement(
        executionID: String, checkpoint: ExecutionEnforcementCheckpoint
    ) throws -> ExecutionEnforcementSnapshot {
        let current = try enforcementSnapshotRequired(executionID: executionID)
        let order: [ExecutionEnforcementCheckpoint] = [
            .accepted, .termSent, .killSent, .vmStopping, .completed,
        ]
        guard let from = order.firstIndex(of: current.checkpoint),
              let to = order.firstIndex(of: checkpoint), to >= from else {
            throw StateStoreError.invalidInput("execution enforcement checkpoint")
        }
        if to == from { return current }
        guard checkpoint != .completed else {
            throw StateStoreError.invalidInput("complete enforcement with result")
        }
        try database.execute(
            """
            UPDATE execution_enforcements SET checkpoint=?
            WHERE execution_id=? AND checkpoint=?;
            """, [.text(checkpoint.rawValue), .text(executionID),
                   .text(current.checkpoint.rawValue)])
        try database.execute(
            "UPDATE operations SET state='running',checkpoint=? WHERE id=? AND state IN ('pending','running');",
            [.text(checkpoint.rawValue), .text(current.operationID)])
        return try enforcementSnapshotRequired(executionID: executionID)
    }

    public func completeExecutionEnforcement(
        executionID: String, requestDigest: String, observedAt: String,
        observedExitCode: Int32? = nil, observedSignal: Int32? = nil,
        vmStopped: Bool, idempotencyExpiresAt: String
    ) throws -> ExecutionSnapshot {
        try requireNonempty([executionID, requestDigest, observedAt, idempotencyExpiresAt])
        guard observedExitCode == nil || observedSignal == nil else {
            throw StateStoreError.invalidInput("execution enforcement observation")
        }
        return try database.transaction {
            let enforcement = try enforcementSnapshotRequired(executionID: executionID)
            guard let row = try database.rows(
                """
                SELECT e.state,e.observed_exit_code,e.observed_signal,
                       i.request_digest,e.operation_id
                FROM executions e JOIN execution_intents i ON i.execution_id=e.id
                WHERE e.id=?;
                """, [.text(executionID)]).first,
                  row.text("request_digest") == requestDigest,
                  let stateRaw = row.text("state"),
                  let state = ExecutionState(rawValue: stateRaw),
                  let executionOperationID = row.text("operation_id") else {
                throw StateStoreError.invalidInput("execution enforcement result identity")
            }
            let storedExit = try row.integer("observed_exit_code").map { value in
                guard let converted = Int32(exactly: value) else {
                    throw StateStoreError.sqlite(
                        code: 20, message: "invalid observed execution exit code")
                }
                return converted
            }
            let storedSignal = try row.integer("observed_signal").map { value in
                guard let converted = Int32(exactly: value) else {
                    throw StateStoreError.sqlite(
                        code: 20, message: "invalid observed execution signal")
                }
                return converted
            }
            guard storedExit == nil || observedExitCode == nil || storedExit == observedExitCode,
                  storedSignal == nil || observedSignal == nil || storedSignal == observedSignal else {
                throw StateStoreError.invalidInput("conflicting enforcement observation")
            }
            let finalExit = observedExitCode ?? storedExit
            let finalSignal = observedSignal ?? storedSignal
            guard finalExit == nil || finalSignal == nil else {
                throw StateStoreError.invalidInput("execution enforcement observation")
            }
            if [.completed, .failed].contains(state) {
                let existing = try executionSnapshot(id: executionID)
                guard existing.reason == enforcement.reason else {
                    throw StateStoreError.invalidState("guest result won enforcement race")
                }
                return existing
            }
            try database.execute(
                """
                UPDATE executions SET state='failed',reason=?,exit_code=NULL,signal=NULL,
                    observed_exit_code=?,observed_signal=?,finished_at=?,
                    vm_stopped_for_enforcement=? WHERE id=?;
                """, [.text(enforcement.reason.rawValue),
                       finalExit.map { .integer(Int64($0)) } ?? .null,
                       finalSignal.map { .integer(Int64($0)) } ?? .null,
                       .text(observedAt), .integer(vmStopped ? 1 : 0),
                       .text(executionID)])
            let result = try CanonicalJSON.objectString(Data(
                "{\"executionId\":\"\(executionID)\",\"reason\":\"\(enforcement.reason.rawValue)\",\"state\":\"failed\",\"vmStoppedForEnforcement\":\(vmStopped)}".utf8))
            try database.execute(
                """
                UPDATE operations SET state='failed',checkpoint='execution-result',
                    result_json=?,error_code=?,completed_at=?
                WHERE id=? AND state IN ('pending','running');
                """, [.text(result), .text(enforcement.reason.rawValue),
                       .text(observedAt), .text(executionOperationID)])
            try database.execute(
                """
                UPDATE execution_enforcements SET checkpoint='completed',completed_at=?
                WHERE execution_id=?;
                """, [.text(observedAt), .text(executionID)])
            try database.execute(
                """
                UPDATE operations SET state='succeeded',checkpoint='completed',
                    result_json=?,completed_at=? WHERE id=? AND state IN ('pending','running');
                """, [.text(result), .text(observedAt), .text(enforcement.operationID)])
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id IN (?,?);",
                [.text(idempotencyExpiresAt), .text(enforcement.operationID),
                 .text(executionOperationID)])
            return try executionSnapshot(id: executionID)
        }
    }

    public func pruneWorkerEvents(runID: String, through sequence: Int64) throws -> Int32 {
        guard let highWater = try database.rows(
            "SELECT last_ingested_sequence FROM runs WHERE id=?;", [.text(runID)])
            .first?.integer("last_ingested_sequence") else {
            throw StateStoreError.notFound("run \(runID)")
        }
        guard sequence <= highWater else {
            throw StateStoreError.invalidInput("cannot prune beyond high-water mark")
        }
        return try database.execute(
            "DELETE FROM worker_events WHERE run_id=? AND sequence<=?;",
            [.text(runID), .integer(sequence)])
    }

    public func confirmTermination(
        runID: String, at timestamp: String, evidence: Data, operationID: String,
        idempotencyExpiresAt: String? = nil
    ) throws {
        let canonicalEvidence = try CanonicalJSON.objectString(evidence)
        try database.transaction {
            guard let vmID = try database.rows(
                "SELECT vm_id FROM runs WHERE id=? AND termination_confirmed_at IS NULL;",
                [.text(runID)]).first?.text("vm_id") else {
                throw StateStoreError.notFound("unterminated run \(runID)")
            }
            try database.execute(
                "UPDATE runs SET termination_confirmed_at=?,termination_evidence=? WHERE id=?;",
                [.text(timestamp), .text(canonicalEvidence), .text(runID)])
            try database.execute(
                "UPDATE leases SET released_at=? WHERE run_id=? AND released_at IS NULL;",
                [.text(timestamp), .text(runID)])
            try database.execute(
                "UPDATE reservations SET released_at=? WHERE run_id=? AND released_at IS NULL;",
                [.text(timestamp), .text(runID)])
            try database.execute(
                "UPDATE vms SET observed_state='Stopped' WHERE id=?;", [.text(vmID)])
            let changed = try database.execute(
                """
                UPDATE operations SET state='succeeded',checkpoint='termination-confirmed',completed_at=?
                WHERE id=? AND run_id=?;
                """, [.text(timestamp), .text(operationID), .text(runID)])
            guard changed == 1 else { throw StateStoreError.notFound("run operation") }
            let keyCount = try database.scalarInt(
                "SELECT count(*) FROM idempotency_keys WHERE operation_id=?;",
                [.text(operationID)])
            if keyCount > 0 && idempotencyExpiresAt == nil {
                throw StateStoreError.invalidInput(
                    "terminal idempotent operation requires retention expiry")
            }
            if let idempotencyExpiresAt {
                try database.execute(
                    "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                    [.text(idempotencyExpiresAt), .text(operationID)])
            }
        }
    }

    /// Every run of the VM is confirmed terminated, and none still holds a
    /// lease or reservation.
    private func releasedFailedRunOwnership(vmID: String) throws -> Bool {
        try database.scalarInt(
            """
            SELECT
              (SELECT count(*) FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL)
              + (SELECT count(*) FROM leases l JOIN runs r ON r.id=l.run_id
                 WHERE r.vm_id=? AND l.released_at IS NULL)
              + (SELECT count(*) FROM reservations s JOIN runs r ON r.id=s.run_id
                 WHERE r.vm_id=? AND s.released_at IS NULL);
            """, [.text(vmID), .text(vmID), .text(vmID)]) == 0
    }

    public func confirmLifecycleTermination(
        runID: String, ownerInstanceID: String, at timestamp: String,
        evidence: Data, operationID: String,
        disposition: TerminationDisposition,
        failureCode: String? = nil, idempotencyExpiresAt: String? = nil,
        failureReason: String? = nil
    ) throws -> VMSnapshot {
        try requireNonempty([runID, ownerInstanceID, timestamp, operationID])
        if disposition == .failed, failureCode?.isEmpty != false {
            throw StateStoreError.invalidInput("failed termination requires error code")
        }
        // W10B: why it failed, as the operation's result `{"reason": ...}`.
        var failureResult: String?
        if let failureReason, disposition == .failed {
            guard !failureReason.isEmpty, failureReason.utf8.count <= 1024, !failureReason.contains("\0") else {
                throw StateStoreError.invalidInput("failure reason")
            }
            failureResult = try CanonicalJSON.objectString(
                JSONSerialization.data(withJSONObject: ["reason": failureReason]))
        }
        if disposition == .stopped, failureCode != nil {
            throw StateStoreError.invalidInput("stopped termination cannot have error code")
        }
        let canonicalEvidence = try CanonicalJSON.objectString(evidence)
        let vmID = try database.transaction {
            let identity = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID,
                states: [.starting, .running, .degraded, .stopping, .terminationUnknown])
            try requireOperation(
                id: operationID, vmID: identity.vmID, runID: runID,
                kinds: [
                    "start", "stop", "cancel-start", "pressure-stop",
                    "execution-enforcement", "reconcile",
                ],
                states: [.pending, .running])
            guard let modeRaw = try database.rows(
                "SELECT mode FROM vms WHERE id=?;", [.text(identity.vmID)])
                .first?.text("mode"), let mode = VMMode(rawValue: modeRaw) else {
                throw StateStoreError.notFound("vm \(identity.vmID)")
            }
            try database.execute(
                "UPDATE runs SET termination_confirmed_at=?,termination_evidence=? WHERE id=?;",
                [.text(timestamp), .text(canonicalEvidence), .text(runID)])
            try database.execute(
                "UPDATE leases SET released_at=? WHERE run_id=? AND released_at IS NULL;",
                [.text(timestamp), .text(runID)])
            try database.execute(
                "UPDATE reservations SET released_at=? WHERE run_id=? AND released_at IS NULL;",
                [.text(timestamp), .text(runID)])

            // C46 (#422): the run has ended, so an execution it didn't
            // finish never will, whatever ended it. What the worker journaled
            // is applied before this; what is still open ends `lost`.
            try markOpenExecutionsLost(runID: runID, observedAt: timestamp)

            let destination: VMObservedState
            if mode == .job {
                destination = .deleting
                guard try database.execute(
                    """
                    UPDATE cleanup_intents SET state='removing',
                        checkpoint='termination-confirmed',last_error=?,retry_after=NULL,
                        attempt_count=0
                    WHERE vm_id=? AND state IN ('armed','waiting_termination');
                    """, [optional(failureCode), .text(identity.vmID)]) == 1 else {
                    throw StateStoreError.constraint("job cleanup intent missing")
                }
            } else {
                destination = disposition == .stopped ? .stopped : .failed
            }
            try database.execute(
                "UPDATE vms SET observed_state=? WHERE id=?;",
                [.text(destination.rawValue), .text(identity.vmID)])
            try finishOperation(
                id: operationID,
                state: disposition == .failed ? .failed : .succeeded,
                checkpoint: "termination-confirmed", errorCode: failureCode,
                completedAt: timestamp, idempotencyExpiresAt: idempotencyExpiresAt,
                resultJSON: failureResult)
            return identity.vmID
        }
        return try vmSnapshot(id: vmID)
    }

    /// W10B: the VM's newest failed operation that has an error code, with
    /// the reason a failed lifecycle operation recorded, if any. Timestamps
    /// are compared to the second (writers differ in fractional seconds);
    /// within one, the user's `vm.*` operation wins over the inner one.
    /// S04A2A: within one second, a decided failure (`WORKER_LOST`) comes
    /// before the uncertainty it resolved (`…_UNKNOWN`, `…_UNCERTAIN`).
    public func latestFailure(vmID: String) throws -> OperationFailureSnapshot? {
        guard let row = try database.rows(
            """
            SELECT id,error_code,result_json,completed_at FROM operations
            WHERE vm_id=? AND state='failed' AND error_code IS NOT NULL
            ORDER BY substr(completed_at,1,19) DESC,
                (error_code LIKE '%\\_UNKNOWN' ESCAPE '\\' OR error_code LIKE '%\\_UNCERTAIN' ESCAPE '\\') ASC,
                (kind LIKE 'vm.%') DESC, created_at DESC LIMIT 1;
            """, [.text(vmID)]).first,
              let id = row.text("id"), let code = row.text("error_code") else { return nil }
        let reason = row.text("result_json")
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["reason"] as? String
        return OperationFailureSnapshot(
            operationID: id, code: code, reason: reason, completedAt: row.text("completed_at"))
    }

    /// S04A2A: the kind of the latest stop requested for RUNID (`stop`,
    /// `pressure-stop`, `execution-enforcement`), whatever its outcome.
    public func requestedStopKind(runID: String) throws -> String? {
        try database.rows(
            """
            SELECT kind FROM operations WHERE run_id=?
              AND kind IN ('stop','pressure-stop','execution-enforcement')
            ORDER BY created_at DESC LIMIT 1;
            """, [.text(runID)]).first?.text("kind")
    }

    public func beginVMDeletion(
        _ request: LifecycleOperationRequest
    ) throws -> OperationSnapshot {
        try requireNonempty([request.id, request.vmID, request.kind, request.createdAt])
        guard request.runID == nil, request.kind == "remove" else {
            throw StateStoreError.invalidInput("remove operation identity")
        }
        return try database.transaction {
            if let existing = try existingMatchingOperation(request) { return existing }
            guard let row = try database.rows(
                "SELECT observed_state FROM vms WHERE id=? AND deleted_at IS NULL;",
                [.text(request.vmID)]).first,
                  let stateRaw = row.text("observed_state"),
                  let state = VMObservedState(rawValue: stateRaw),
                  [.stopped, .failed, .deleting].contains(state) else {
                throw StateStoreError.invalidInput("VM cannot be removed in its current state")
            }
            guard try database.scalarInt(
                """
                SELECT count(*) FROM runs
                WHERE vm_id=? AND termination_confirmed_at IS NULL;
                """, [.text(request.vmID)]) == 0 else {
                throw StateStoreError.constraint("unterminated run blocks removal")
            }
            try database.execute(
                """
                INSERT INTO operations
                  (id,vm_id,kind,state,checkpoint,created_at)
                VALUES (?,?,'remove','running','deletion-recorded',?);
                """, [.text(request.id), .text(request.vmID), .text(request.createdAt)])
            try database.execute(
                "UPDATE vms SET observed_state='Deleting' WHERE id=?;",
                [.text(request.vmID)])
            if try database.scalarInt(
                "SELECT count(*) FROM cleanup_intents WHERE vm_id=?;",
                [.text(request.vmID)]) > 0 {
                guard try database.execute(
                    """
                    UPDATE cleanup_intents SET operation_id=?,state='removing',
                        checkpoint='deletion-recorded',retry_after=NULL,last_error=NULL,
                        attempt_count=0 WHERE vm_id=?;
                    """, [.text(request.id), .text(request.vmID)]) == 1 else {
                    throw StateStoreError.constraint("cleanup intent cannot begin deletion")
                }
            } else {
                try database.execute(
                    """
                    INSERT INTO cleanup_intents
                      (vm_id,operation_id,state,checkpoint)
                    VALUES (?,?,'removing','deletion-recorded');
                    """, [.text(request.vmID), .text(request.id)])
            }
            return try operationSnapshot(id: request.id)
        }
    }

    public func finishVMDeletion(
        vmID: String, operationID: String, completedAt: String
    ) throws -> VMSnapshot {
        try requireNonempty([vmID, operationID, completedAt])
        try database.transaction {
            try requireOperation(
                id: operationID, vmID: vmID, runID: nil,
                kinds: ["remove"], states: [.running])
            guard try database.scalarInt(
                "SELECT count(*) FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL;",
                [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("unterminated run blocks deletion")
            }
            guard try database.scalarInt(
                """
                SELECT count(*) FROM leases l JOIN disks d ON d.id=l.disk_id
                WHERE d.vm_id=? AND l.released_at IS NULL;
                """, [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("live disk lease blocks deletion")
            }
            guard try database.scalarInt(
                "SELECT count(*) FROM disks WHERE vm_id=? AND state<>'deleted';",
                [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("writable disk must be deleted first")
            }
            guard try database.scalarInt(
                "SELECT count(*) FROM disk_attachments WHERE vm_id=?;", [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("disk attachment must be removed first")
            }
            guard try database.scalarInt(
                "SELECT count(*) FROM reservations WHERE vm_id=? AND released_at IS NULL;",
                [.text(vmID)]) == 0 else {
                throw StateStoreError.constraint("live reservation blocks deletion")
            }
            guard try database.execute(
                """
                UPDATE vms SET observed_state='Deleted',deleted_at=?
                WHERE id=? AND observed_state='Deleting';
                """, [.text(completedAt), .text(vmID)]) == 1 else {
                throw StateStoreError.invalidInput("VM is not deleting")
            }
            guard try database.execute(
                """
                UPDATE cleanup_intents SET state='done',checkpoint='deleted',
                    retry_after=NULL,last_error=NULL,attempt_count=0
                    WHERE vm_id=? AND state='removing';
                """, [.text(vmID)]) == 1 else {
                throw StateStoreError.constraint("cleanup intent is not removing")
            }
            try database.execute(
                """
                DELETE FROM artifact_refs
                WHERE owner_kind='vm_spec' AND owner_id IN (
                  SELECT vm_id || ':' || generation FROM vm_specs WHERE vm_id=?
                );
                """, [.text(vmID)])
            try finishOperation(
                id: operationID, state: .succeeded,
                checkpoint: "deleted", completedAt: completedAt)
        }
        return try vmSnapshot(id: vmID)
    }

    public func vm(id: String) throws -> VMSnapshot { try vmSnapshot(id: id) }
    public func run(id: String) throws -> RunSnapshot { try runSnapshot(id: id) }

    public func vms(includeDeleted: Bool = false) throws -> [VMSnapshot] {
        let clause = includeDeleted ? "" : "WHERE v.deleted_at IS NULL"
        let rows = try database.rows(
            """
            SELECT v.id FROM vms v \(clause)
            ORDER BY v.created_at,v.id;
            """)
        return try rows.compactMap { row in
            guard let id = row.text("id") else { return nil }
            return try vmSnapshot(id: id)
        }
    }

    public func currentSpec(vmID: String) throws -> VMCurrentSpecSnapshot {
        guard let row = try database.rows(
            """
            SELECT s.vm_id,s.generation,s.normalized_json,s.image_digest,
                   s.runtime_digest,s.profile_id,s.created_at
            FROM vm_specs s JOIN vms v
              ON v.id=s.vm_id AND v.current_spec_generation=s.generation
            WHERE s.vm_id=?;
            """, [.text(vmID)]).first,
              let identifier = row.text("vm_id"),
              let generation = row.integer("generation"),
              let normalized = row.text("normalized_json"),
              let image = row.text("image_digest"),
              let runtime = row.text("runtime_digest"),
              let profile = row.text("profile_id"),
              let created = row.text("created_at") else {
            throw StateStoreError.notFound("current spec for \(vmID)")
        }
        return VMCurrentSpecSnapshot(
            vmID: identifier, generation: generation, normalizedJSON: normalized,
            imageDigest: image, runtimeDigest: runtime, profileID: profile,
            createdAt: created)
    }

    public func cleanupIntent(vmID: String) throws -> CleanupIntentSnapshot? {
        guard let row = try database.rows(
            """
            SELECT vm_id,operation_id,state,checkpoint,retry_after,last_error,attempt_count
            FROM cleanup_intents WHERE vm_id=?;
            """, [.text(vmID)]).first else { return nil }
        guard let identifier = row.text("vm_id"), let state = row.text("state"),
              let checkpoint = row.text("checkpoint"),
              let attemptCount = row.integer("attempt_count") else {
            throw StateStoreError.sqlite(code: 20, message: "invalid cleanup row")
        }
        return CleanupIntentSnapshot(
            vmID: identifier, operationID: row.text("operation_id"),
            state: state, checkpoint: checkpoint,
            retryAfter: row.text("retry_after"), lastError: row.text("last_error"),
            attemptCount: attemptCount)
    }

    public func recoveryInventory() throws -> [RecoveryRunSnapshot] {
        let rows = try database.rows(
            """
            SELECT r.id FROM runs r
            WHERE r.termination_confirmed_at IS NULL ORDER BY r.started_at,r.id;
            """)
        return try rows.map { row in
            guard let runID = row.text("id") else {
                throw StateStoreError.sqlite(code: 20, message: "invalid recovery row")
            }
            return try recoverySnapshot(runID: runID)
        }
    }

    /// C53: the inventory item of one run not yet confirmed terminated, or
    /// nil, without building the whole inventory.
    public func recoveryItem(runID: String) throws -> RecoveryRunSnapshot? {
        guard try database.rows(
            "SELECT 1 FROM runs WHERE id=? AND termination_confirmed_at IS NULL;",
            [.text(runID)]).first != nil else { return nil }
        return try recoverySnapshot(runID: runID)
    }

    /// C53: the inventory item of a VM's run not yet confirmed terminated
    /// (at most one, `one_unterminated_run`), or nil.
    public func recoveryItem(vmID: String) throws -> RecoveryRunSnapshot? {
        guard let runID = try database.rows(
            "SELECT id FROM runs WHERE vm_id=? AND termination_confirmed_at IS NULL;",
            [.text(vmID)]).first?.text("id") else { return nil }
        return try recoverySnapshot(runID: runID)
    }

    private func recoverySnapshot(runID: String) throws -> RecoveryRunSnapshot {
        let run = try runSnapshot(id: runID)
        let vm = try vmSnapshot(id: run.vmID)
        let kinds: [String]
        switch vm.observedState {
        case .starting: kinds = ["start"]
        case .stopping: kinds = ["stop", "cancel-start", "pressure-stop"]
        default: kinds = ["reconcile"]
        }
        let placeholders = kinds.map { _ in "?" }.joined(separator: ",")
        let arguments = [SQLiteValue.text(run.vmID)] + kinds.map(SQLiteValue.text)
        let activeRows = try database.rows(
            """
            SELECT id FROM operations WHERE vm_id=?
              AND kind IN (\(placeholders)) AND state IN ('pending','running')
            ORDER BY created_at DESC,id DESC;
            """, arguments)
        guard activeRows.count <= 1 else {
            throw StateStoreError.constraint("multiple active lifecycle operations")
        }
        let active = try activeRows.first.flatMap { row -> OperationSnapshot? in
            guard let id = row.text("id") else {
                throw StateStoreError.sqlite(code: 20, message: "invalid operation row")
            }
            return try operationSnapshot(id: id)
        }
        return RecoveryRunSnapshot(
            vm: vm, run: run, cleanup: try cleanupIntent(vmID: run.vmID),
            activeOperation: active)
    }

    public func operation(id: String) throws -> OperationSnapshot {
        try operationSnapshot(id: id)
    }

    /// Operations of the given kinds that are still pending or running, in
    /// creation order (startup recovery of API-driven work).
    public func nonterminalOperations(kinds: [String]) throws -> [OperationSnapshot] {
        guard !kinds.isEmpty else { return [] }
        let marks = kinds.map { _ in "?" }.joined(separator: ",")
        return try database.rows(
            """
            SELECT id FROM operations WHERE kind IN (\(marks))
            AND state IN ('pending','running') ORDER BY created_at,id;
            """, kinds.map { .text($0) }).compactMap { $0.text("id") }
            .map { try operationSnapshot(id: $0) }
    }

    /// C37 (#413): the latest operations of `kind` whose result names
    /// `name`, newest first. It reads the latest `scan` rows of that kind and
    /// filters here, so it needs no SQL JSON functions.
    public func recentOperations(kind: String, resultName name: String, limit: Int = 5,
                                 scan: Int = 200) throws -> [OperationSnapshot] {
        try requireNonempty([kind, name])
        return try database.rows(
            """
            SELECT id,result_json FROM operations WHERE kind=?
            ORDER BY created_at DESC,id DESC LIMIT ?;
            """, [.text(kind), .integer(Int64(scan))]).filter { row in
                guard let text = row.text("result_json"),
                      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                else { return false }
                return object["name"] as? String == name
            }.prefix(limit).compactMap { $0.text("id") }.map { try operationSnapshot(id: $0) }
    }

    private func operationSnapshot(id: String) throws -> OperationSnapshot {
        guard let row = try database.rows(
            """
            SELECT id,vm_id,run_id,kind,state,checkpoint,cancel_requested,
                   result_json,error_code,completed_at
            FROM operations WHERE id=?;
            """,
            [.text(id)]).first,
              let identifier = row.text("id"), let kind = row.text("kind"),
              let stateRaw = row.text("state"), let state = OperationState(rawValue: stateRaw),
              let checkpoint = row.text("checkpoint"),
              let cancelRequested = row.integer("cancel_requested") else {
            throw StateStoreError.notFound("operation \(id)")
        }
        return OperationSnapshot(
            id: identifier, vmID: row.text("vm_id"), runID: row.text("run_id"),
            kind: kind, state: state, checkpoint: checkpoint,
            cancelRequested: cancelRequested == 1, resultJSON: row.text("result_json"),
            errorCode: row.text("error_code"), completedAt: row.text("completed_at"))
    }

    private func jobIntentSnapshot(operationID: String) throws -> JobIntentSnapshot {
        guard let row = try database.rows(
            """
            SELECT j.operation_id,j.vm_id,j.run_id,j.create_operation_id,
                   j.start_operation_id,j.execution_id,j.execution_operation_id,
                   j.writable_disk_id,j.canonical_spec_json,j.request_digest,
                   j.state,j.checkpoint,j.retry_after,j.last_error,j.attempt_count,
                   j.created_at,j.updated_at,o.cancel_requested
            FROM job_intents j JOIN operations o ON o.id=j.operation_id
            WHERE j.operation_id=?;
            """, [.text(operationID)]).first,
              let identifier = row.text("operation_id"),
              let vmID = row.text("vm_id"),
              let runID = row.text("run_id"),
              let createOperationID = row.text("create_operation_id"),
              let startOperationID = row.text("start_operation_id"),
              let executionID = row.text("execution_id"),
              let executionOperationID = row.text("execution_operation_id"),
              let writableDiskID = row.text("writable_disk_id"),
              let canonicalSpecJSON = row.text("canonical_spec_json"),
              let requestDigest = row.text("request_digest"),
              let state = row.text("state"),
              let checkpoint = row.text("checkpoint"),
              let attemptCount = row.integer("attempt_count"),
              let cancelRequested = row.integer("cancel_requested"),
              let createdAt = row.text("created_at"),
              let updatedAt = row.text("updated_at") else {
            throw StateStoreError.notFound("job intent \(operationID)")
        }
        return JobIntentSnapshot(
            identity: JobIdentity(
                operationID: identifier, vmID: vmID, runID: runID,
                createOperationID: createOperationID,
                startOperationID: startOperationID, executionID: executionID,
                executionOperationID: executionOperationID,
                writableDiskID: writableDiskID),
            canonicalSpecJSON: canonicalSpecJSON, requestDigest: requestDigest,
            state: state, checkpoint: checkpoint, retryAfter: row.text("retry_after"),
            lastError: row.text("last_error"), attemptCount: attemptCount,
            cancelRequested: cancelRequested == 1, createdAt: createdAt,
            updatedAt: updatedAt)
    }

    private func executionSnapshot(id: String) throws -> ExecutionSnapshot {
        guard let row = try database.rows(
            """
            SELECT id,vm_id,run_id,operation_id,kind,state,reason,
                   CASE WHEN reason IN ('timed_out','cancelled','lost')
                        THEN observed_exit_code ELSE exit_code END AS result_exit_code,
                   CASE WHEN reason IN ('timed_out','cancelled','lost')
                        THEN observed_signal ELSE signal END AS result_signal,
                   deadline_at,started_at,finished_at,logs_truncated,
                   vm_stopped_for_enforcement
            FROM executions WHERE id=?;
            """, [.text(id)]).first,
              let identifier = row.text("id"), let vmID = row.text("vm_id"),
              let runID = row.text("run_id"), let operationID = row.text("operation_id"),
              let kindRaw = row.text("kind"), let kind = ExecutionKind(rawValue: kindRaw),
              let stateRaw = row.text("state"), let state = ExecutionState(rawValue: stateRaw),
              let logs = row.integer("logs_truncated"),
              let stopped = row.integer("vm_stopped_for_enforcement") else {
            throw StateStoreError.notFound("execution \(id)")
        }
        let reason: ExecutionReason?
        if let raw = row.text("reason") {
            guard let parsed = ExecutionReason(rawValue: raw) else {
                throw StateStoreError.sqlite(code: 20, message: "invalid execution reason")
            }
            reason = parsed
        } else { reason = nil }
        let exitCode = try row.integer("result_exit_code").map {
            guard let value = Int32(exactly: $0) else {
                throw StateStoreError.sqlite(code: 20, message: "invalid execution exit code")
            }
            return value
        }
        let signal = try row.integer("result_signal").map {
            guard let value = Int32(exactly: $0) else {
                throw StateStoreError.sqlite(code: 20, message: "invalid execution signal")
            }
            return value
        }
        return ExecutionSnapshot(
            id: identifier, vmID: vmID, runID: runID, operationID: operationID,
            kind: kind, state: state, reason: reason, exitCode: exitCode,
            signal: signal, deadlineAt: row.text("deadline_at"),
            startedAt: row.text("started_at"), finishedAt: row.text("finished_at"),
            logsTruncated: logs == 1, vmStoppedForEnforcement: stopped == 1)
    }

    /// Timestamps are written with fractional seconds; a peer may omit them.
    private static func parseTimestamp(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: value) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: value)
    }

    private func enforcementSnapshot(
        executionID: String? = nil, operationID: String? = nil
    ) throws -> ExecutionEnforcementSnapshot? {
        guard (executionID == nil) != (operationID == nil) else {
            throw StateStoreError.invalidInput("execution enforcement lookup")
        }
        let column = executionID != nil ? "execution_id" : "operation_id"
        let value = executionID ?? operationID!
        guard let row = try database.rows(
            """
            SELECT execution_id,operation_id,reason,checkpoint,requested_at,completed_at
            FROM execution_enforcements WHERE \(column)=?;
            """, [.text(value)]).first else { return nil }
        guard let id = row.text("execution_id"),
              let operation = row.text("operation_id"),
              let reasonRaw = row.text("reason"),
              let reason = ExecutionReason(rawValue: reasonRaw),
              let checkpointRaw = row.text("checkpoint"),
              let checkpoint = ExecutionEnforcementCheckpoint(rawValue: checkpointRaw),
              let requestedAt = row.text("requested_at") else {
            throw StateStoreError.sqlite(code: 20, message: "invalid enforcement row")
        }
        return ExecutionEnforcementSnapshot(
            executionID: id, operationID: operation, reason: reason,
            checkpoint: checkpoint, requestedAt: requestedAt,
            completedAt: row.text("completed_at"))
    }

    private func enforcementSnapshotRequired(
        executionID: String
    ) throws -> ExecutionEnforcementSnapshot {
        guard let value = try enforcementSnapshot(executionID: executionID) else {
            throw StateStoreError.notFound("execution enforcement \(executionID)")
        }
        return value
    }

    private func applyExecutionEvent(
        runID: String, type: String, metadata: String, receivedAt: String
    ) throws {
        guard ["execution-intent", "execution-started", "execution-result"].contains(type)
        else { return }
        let document: StrictJSONDocument
        do { document = try StrictJSONDocument.parse(Data(metadata.utf8), maximumDepth: 4) }
        catch { throw StateStoreError.invalidInput("execution journal metadata") }
        guard case .object(let object) = document.root else {
            throw StateStoreError.invalidInput("execution journal metadata")
        }
        func exact(_ keys: Set<String>) throws {
            guard Set(object.keys) == keys else {
                throw StateStoreError.invalidInput("execution journal fields")
            }
        }
        func string(_ key: String) throws -> String {
            guard case .string(let value)? = object[key], !value.isEmpty else {
                throw StateStoreError.invalidInput("execution journal \(key)")
            }
            return value
        }
        let id = try string("executionId")
        let digest = try string("requestDigest")
        switch type {
        case "execution-intent":
            try exact(["executionId", "requestDigest", "kind"])
            let kind = try string("kind")
            guard let row = try database.rows(
                """
                SELECT e.run_id,e.kind,i.request_digest FROM executions e
                JOIN execution_intents i ON i.execution_id=e.id WHERE e.id=?;
                """, [.text(id)]).first,
                  row.text("run_id") == runID, row.text("kind") == kind,
                  row.text("request_digest") == digest else {
                throw StateStoreError.invalidInput("execution journal intent mismatch")
            }
        case "execution-started":
            try exact(["executionId", "requestDigest", "observedAt"])
            try applyExecutionStarted(
                id: id, runID: runID, requestDigest: digest,
                observedAt: try string("observedAt"))
        case "execution-result":
            let required: Set<String> = [
                "executionId", "requestDigest", "state", "reason", "observedAt",
                "exitCode", "signal",
            ]
            try exact(required)
            guard let reason = ExecutionReason(rawValue: try string("reason")) else {
                throw StateStoreError.invalidInput("execution journal reason")
            }
            guard reason != .lost else {
                throw StateStoreError.invalidInput("worker cannot assert execution loss")
            }
            func optionalInt32(_ key: String) throws -> Int32? {
                let value = try string(key)
                if value == "null" { return nil }
                guard let parsed = Int32(value) else {
                    throw StateStoreError.invalidInput("execution journal \(key)")
                }
                return parsed
            }
            let evidence = ExecutionResultEvidence(
                reason: reason, exitCode: try optionalInt32("exitCode"),
                signal: try optionalInt32("signal"), observedAt: try string("observedAt"),
                idempotencyExpiresAt: try Self.retentionExpiry(after: receivedAt))
            let expectedState = [ExecutionReason.exited, .signaled].contains(reason)
                ? ExecutionState.completed : .failed
            guard try string("state") == expectedState.rawValue else {
                throw StateStoreError.invalidInput("execution journal state")
            }
            try applyExecutionResult(
                id: id, runID: runID, requestDigest: digest, evidence: evidence)
        default: break
        }
    }

    private func applyExecutionStarted(
        id: String, runID: String?, requestDigest: String, observedAt: String
    ) throws {
        guard let row = try database.rows(
            """
            SELECT e.run_id,e.operation_id,e.state,e.reason,e.started_at,i.request_digest
            FROM executions e JOIN execution_intents i ON i.execution_id=e.id
            WHERE e.id=?;
            """, [.text(id)]).first,
              runID == nil || row.text("run_id") == runID,
              row.text("request_digest") == requestDigest,
              let stateRaw = row.text("state"), let state = ExecutionState(rawValue: stateRaw),
              let operationID = row.text("operation_id") else {
            throw StateStoreError.invalidInput("execution start identity")
        }
        if state == .running {
            guard row.text("started_at") == observedAt else {
                throw StateStoreError.invalidInput("conflicting execution start evidence")
            }
            return
        }
        // C40 (#423): the worker's direct response can record the start and
        // the result before the journal's `execution-started` is ingested.
        // That record is then the same start, already applied; refusing it
        // stopped journal ingestion for the whole run. A terminal execution
        // with no start yet keeps the start as an observation; a different
        // start, or a start for one that failed to start, is still a conflict.
        if [.completed, .failed].contains(state) {
            switch row.text("started_at") {
            case observedAt?:
                return
            case nil where row.text("reason") != ExecutionReason.startFailed.rawValue:
                try database.execute(
                    "UPDATE executions SET started_at=? WHERE id=? AND started_at IS NULL;",
                    [.text(observedAt), .text(id)])
                return
            default:
                throw StateStoreError.invalidInput("conflicting execution start evidence")
            }
        }
        try database.execute(
            "UPDATE executions SET state='running',started_at=? WHERE id=?;",
            [.text(observedAt), .text(id)])
        try database.execute(
            """
            UPDATE operations SET state='running',checkpoint='execution-started'
            WHERE id=? AND state='pending';
            """, [.text(operationID)])
    }

    private func applyExecutionResult(
        id: String, runID: String?, requestDigest: String,
        evidence: ExecutionResultEvidence, allowLost: Bool = false
    ) throws {
        var evidence = evidence
        guard allowLost || evidence.reason != .lost else {
            throw StateStoreError.invalidInput(
                "lost requires confirmed run termination")
        }
        guard (evidence.reason == .exited) == (evidence.exitCode != nil),
              (evidence.reason == .signaled) == (evidence.signal != nil),
              evidence.exitCode == nil || evidence.signal == nil else {
            throw StateStoreError.invalidInput("execution result fields")
        }
        guard let row = try database.rows(
            """
            SELECT e.run_id,e.operation_id,e.state,e.reason,e.exit_code,e.signal,
                   e.observed_exit_code,e.observed_signal,e.finished_at,e.deadline_at,
                   i.request_digest
            FROM executions e JOIN execution_intents i ON i.execution_id=e.id
            WHERE e.id=?;
            """, [.text(id)]).first,
              runID == nil || row.text("run_id") == runID,
              row.text("request_digest") == requestDigest,
              let stateRaw = row.text("state"), let state = ExecutionState(rawValue: stateRaw),
              let operationID = row.text("operation_id") else {
            throw StateStoreError.invalidInput("execution result identity")
        }
        // A signal observed at or after the host-managed deadline is the
        // deadline's effect (W09A1): the reason is timed_out, labelled
        // independently of the observed signal, which is kept as the
        // observation (api.md). Whichever side delivered the signal first,
        // the record never reads as an ordinary signal death.
        var deadlineSignal: Int32?
        if evidence.reason == .signaled, let deadline = row.text("deadline_at"),
           let deadlineDate = Self.parseTimestamp(deadline),
           let observedDate = Self.parseTimestamp(evidence.observedAt), observedDate >= deadlineDate {
            deadlineSignal = evidence.signal
            evidence = ExecutionResultEvidence(
                reason: .timedOut, observedAt: evidence.observedAt,
                idempotencyExpiresAt: evidence.idempotencyExpiresAt)
        }
        let guestObserved = [ExecutionReason.exited, .signaled].contains(evidence.reason)
        let destination: ExecutionState = guestObserved ? .completed : .failed
        if try database.scalarInt(
            "SELECT count(*) FROM execution_enforcements WHERE execution_id=? AND checkpoint<>'completed';",
            [.text(id)]) == 1 {
            let existingExit = row.integer("observed_exit_code")
            let existingSignal = row.integer("observed_signal")
            guard existingExit == nil || evidence.exitCode == nil
                    || existingExit == evidence.exitCode.map(Int64.init),
                  existingSignal == nil || evidence.signal == nil
                    || existingSignal == evidence.signal.map(Int64.init),
                  !(existingExit != nil && evidence.signal != nil),
                  !(existingSignal != nil && evidence.exitCode != nil) else {
                throw StateStoreError.invalidInput("conflicting enforcement observation")
            }
            try database.execute(
                """
                UPDATE executions SET
                    observed_exit_code=COALESCE(observed_exit_code,?),
                    observed_signal=COALESCE(observed_signal,?) WHERE id=?;
                """, [evidence.exitCode.map { .integer(Int64($0)) } ?? .null,
                       (evidence.signal ?? deadlineSignal).map { .integer(Int64($0)) } ?? .null,
                       .text(id)])
            return
        }
        // The guest's own result can reach the journal after the enforcement
        // that cancelled or timed the execution out has completed (W01D: a
        // USR2-escalated cancellation). It is an observation of the same end,
        // labelled independently (api.md), never a conflicting result that
        // would stop journal ingestion for the whole run.
        if state == .failed, ["cancelled", "timed_out"].contains(row.text("reason")),
           guestObserved || deadlineSignal != nil,
           try database.scalarInt(
            "SELECT count(*) FROM execution_enforcements WHERE execution_id=? AND checkpoint='completed';",
            [.text(id)]) == 1 {
            let observedSignal = evidence.signal ?? deadlineSignal
            let existingExit = row.integer("observed_exit_code")
            let existingSignal = row.integer("observed_signal")
            guard existingExit == nil || evidence.exitCode == nil
                    || existingExit == evidence.exitCode.map(Int64.init),
                  existingSignal == nil || observedSignal == nil
                    || existingSignal == observedSignal.map(Int64.init),
                  !(existingExit != nil && observedSignal != nil),
                  !(existingSignal != nil && evidence.exitCode != nil) else {
                throw StateStoreError.invalidInput("conflicting enforcement observation")
            }
            try database.execute(
                """
                UPDATE executions SET
                    observed_exit_code=COALESCE(observed_exit_code,?),
                    observed_signal=COALESCE(observed_signal,?) WHERE id=?;
                """, [evidence.exitCode.map { .integer(Int64($0)) } ?? .null,
                       observedSignal.map { .integer(Int64($0)) } ?? .null, .text(id)])
            return
        }
        if [.completed, .failed].contains(state) {
            guard state == destination, row.text("reason") == evidence.reason.rawValue,
                  row.integer("exit_code") == evidence.exitCode.map(Int64.init),
                  row.integer("signal") == evidence.signal.map(Int64.init),
                  row.text("finished_at") == evidence.observedAt else {
                throw StateStoreError.invalidInput("conflicting execution result evidence")
            }
            return
        }
        let keyCount = try database.scalarInt(
            "SELECT count(*) FROM idempotency_keys WHERE operation_id=?;",
            [.text(operationID)])
        guard keyCount == 0 || evidence.idempotencyExpiresAt != nil else {
            throw StateStoreError.invalidInput(
                "terminal idempotent execution requires retention expiry")
        }
        try database.execute(
            """
            UPDATE executions SET state=?,reason=?,exit_code=?,signal=?,finished_at=?,
                observed_signal=COALESCE(observed_signal,?)
            WHERE id=? AND state IN ('pending','running');
            """, [.text(destination.rawValue), .text(evidence.reason.rawValue),
                   evidence.exitCode.map { .integer(Int64($0)) } ?? .null,
                   evidence.signal.map { .integer(Int64($0)) } ?? .null,
                   .text(evidence.observedAt),
                   deadlineSignal.map { .integer(Int64($0)) } ?? .null, .text(id)])
        let resultNode = JSONNode.object([
            "executionId": .string(id), "state": .string(destination.rawValue),
            "reason": .string(evidence.reason.rawValue),
            "exitCode": evidence.exitCode.map { .integer(Int64($0)) } ?? .null,
            "signal": evidence.signal.map { .integer(Int64($0)) } ?? .null,
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let result = String(decoding: try encoder.encode(resultNode), as: UTF8.self)
        try database.execute(
            """
            UPDATE operations SET state=?,checkpoint='execution-result',result_json=?,
                error_code=?,completed_at=? WHERE id=? AND state IN ('pending','running');
            """, [.text(guestObserved ? OperationState.succeeded.rawValue
                                      : OperationState.failed.rawValue),
                   .text(result), guestObserved ? .null : .text(evidence.reason.rawValue),
                   .text(evidence.observedAt), .text(operationID)])
        if let expiry = evidence.idempotencyExpiresAt {
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(expiry), .text(operationID)])
        }
    }

    private static func retentionExpiry(after value: String) throws -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parsed = parser.date(from: value) ?? {
            parser.formatOptions = [.withInternetDateTime]
            return parser.date(from: value)
        }()
        guard let parsed else {
            throw StateStoreError.invalidInput("execution journal timestamp")
        }
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.string(from: parsed.addingTimeInterval(24 * 60 * 60))
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        guard let parsed = UUID(uuidString: value) else { return false }
        return parsed.uuidString.lowercased() == value
    }

    public func inspect() throws -> StateStoreInspection {
        let foreignRows = try database.rows("PRAGMA foreign_key_check;")
        return StateStoreInspection(
            schemaVersion: Int(try database.scalarInt("PRAGMA user_version;")),
            journalMode: try database.scalarText("PRAGMA journal_mode;"),
            integrityCheck: try database.scalarText("PRAGMA integrity_check;"),
            foreignKeyViolationCount: foreignRows.count,
            vmCount: Int(try database.scalarInt("SELECT count(*) FROM vms;")),
            operationCount: Int(try database.scalarInt("SELECT count(*) FROM operations;")),
            cleanupIntentCount: Int(try database.scalarInt("SELECT count(*) FROM cleanup_intents;")),
            liveRunCount: Int(try database.scalarInt(
                "SELECT count(*) FROM runs WHERE termination_confirmed_at IS NULL;")),
            liveLeaseCount: Int(try database.scalarInt(
                "SELECT count(*) FROM leases WHERE released_at IS NULL;")),
            liveReservationBytes: try database.scalarInt(
                "SELECT coalesce(sum(bytes),0) FROM reservations WHERE released_at IS NULL;"),
            backupCount: (try? FileManager.default.contentsOfDirectory(
                at: backupDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "sqlite3" }.count) ?? 0)
    }

    @discardableResult
    public func releaseEmergencyReserve() throws -> Bool {
        guard FileManager.default.fileExists(atPath: emergencyReserveURL.path) else { return false }
        try FileManager.default.removeItem(at: emergencyReserveURL)
        return true
    }

    private func requireOperation(
        id: String, vmID: String, runID: String?,
        kinds: Set<String>, states: Set<OperationState>
    ) throws {
        guard let row = try database.rows(
            "SELECT vm_id,run_id,kind,state FROM operations WHERE id=?;",
            [.text(id)]).first,
              row.text("vm_id") == vmID,
              row.text("run_id") == runID,
              let kind = row.text("kind"), kinds.contains(kind),
              let rawState = row.text("state"),
              let state = OperationState(rawValue: rawState), states.contains(state) else {
            throw StateStoreError.invalidInput("operation identity or state mismatch")
        }
    }

    private func finishOperation(
        id: String, state: OperationState, checkpoint: String,
        errorCode: String? = nil, completedAt: String,
        idempotencyExpiresAt: String? = nil, resultJSON: String? = nil
    ) throws {
        guard [.succeeded, .failed, .cancelled].contains(state) else {
            throw StateStoreError.invalidInput("lifecycle operation result must be terminal")
        }
        let keyCount = try database.scalarInt(
            "SELECT count(*) FROM idempotency_keys WHERE operation_id=?;", [.text(id)])
        if keyCount > 0 && idempotencyExpiresAt == nil {
            throw StateStoreError.invalidInput(
                "terminal idempotent operation requires retention expiry")
        }
        guard try database.execute(
            """
            UPDATE operations SET state=?,checkpoint=?,error_code=?,completed_at=?,
                result_json=COALESCE(?,result_json)
            WHERE id=? AND state IN ('pending','running');
            """, [.text(state.rawValue), .text(checkpoint), optional(errorCode),
                   .text(completedAt), optional(resultJSON), .text(id)]) == 1 else {
            throw StateStoreError.invalidInput("operation is already terminal")
        }
        if let idempotencyExpiresAt {
            try database.execute(
                "UPDATE idempotency_keys SET expires_at=? WHERE operation_id=?;",
                [.text(idempotencyExpiresAt), .text(id)])
        }
    }

    private func existingMatchingOperation(
        _ request: LifecycleOperationRequest
    ) throws -> OperationSnapshot? {
        guard let row = try database.rows(
            "SELECT vm_id,run_id,kind FROM operations WHERE id=?;",
            [.text(request.id)]).first else { return nil }
        guard row.text("vm_id") == request.vmID,
              row.text("run_id") == request.runID,
              row.text("kind") == request.kind else {
            throw StateStoreError.constraint("operation identity conflict")
        }
        return try operationSnapshot(id: request.id)
    }

    private func requireLiveRun(
        runID: String, ownerInstanceID: String? = nil, vmID: String? = nil,
        states: Set<VMObservedState>
    ) throws -> (vmID: String, ownerInstanceID: String) {
        guard let row = try database.rows(
            """
            SELECT r.vm_id,r.owner_instance_id,v.observed_state
            FROM runs r JOIN vms v ON v.id=r.vm_id
            WHERE r.id=? AND r.termination_confirmed_at IS NULL;
            """, [.text(runID)]).first,
              let actualVMID = row.text("vm_id"),
              let actualOwner = row.text("owner_instance_id"),
              let rawState = row.text("observed_state"),
              let state = VMObservedState(rawValue: rawState), states.contains(state),
              ownerInstanceID == nil || ownerInstanceID == actualOwner,
              vmID == nil || vmID == actualVMID else {
            throw StateStoreError.invalidInput("live run identity or state mismatch")
        }
        return (actualVMID, actualOwner)
    }

    private func transitionLiveRun(
        runID: String, ownerInstanceID: String,
        from states: Set<VMObservedState>, to destination: VMObservedState
    ) throws -> VMSnapshot {
        let vmID = try database.transaction {
            let identity = try requireLiveRun(
                runID: runID, ownerInstanceID: ownerInstanceID, states: states)
            try database.execute(
                "UPDATE vms SET observed_state=? WHERE id=?;",
                [.text(destination.rawValue), .text(identity.vmID)])
            return identity.vmID
        }
        return try vmSnapshot(id: vmID)
    }

    private func vmSnapshot(id: String) throws -> VMSnapshot {
        guard let row = try database.rows(
            """
            SELECT v.id,v.name,v.mode,v.current_spec_generation,v.observed_state,
                   v.cleanup_policy,c.state AS cleanup_state
            FROM vms v LEFT JOIN cleanup_intents c ON c.vm_id=v.id WHERE v.id=?;
            """, [.text(id)]).first,
              let identifier = row.text("id"), let name = row.text("name"),
              let modeRaw = row.text("mode"), let mode = VMMode(rawValue: modeRaw),
              let generation = row.integer("current_spec_generation"),
              let stateRaw = row.text("observed_state"),
              let state = VMObservedState(rawValue: stateRaw),
              let cleanupRaw = row.text("cleanup_policy"),
              let cleanup = CleanupPolicy(rawValue: cleanupRaw) else {
            throw StateStoreError.notFound("vm \(id)")
        }
        return VMSnapshot(
            id: identifier, name: name, mode: mode,
            currentSpecGeneration: generation, observedState: state,
            cleanupPolicy: cleanup, cleanupState: row.text("cleanup_state"))
    }

    private func runSnapshot(id: String) throws -> RunSnapshot {
        guard let row = try database.rows(
            """
            SELECT r.id,r.vm_id,r.boot_spec_generation,
                   r.applied_network_spec_generation,r.owner_instance_id,
                   r.owner_pid,r.owner_start_identity,
                   r.termination_confirmed_at,r.last_ingested_sequence,
                   (SELECT count(*) FROM leases l WHERE l.run_id=r.id AND l.released_at IS NULL) live_leases,
                   (SELECT coalesce(sum(bytes),0) FROM reservations x
                    WHERE x.run_id=r.id AND x.released_at IS NULL) live_reservation_bytes
            FROM runs r WHERE r.id=?;
            """, [.text(id)]).first,
              let identifier = row.text("id"), let vmID = row.text("vm_id"),
              let generation = row.integer("boot_spec_generation"),
              let owner = row.text("owner_instance_id"),
              let highWater = row.integer("last_ingested_sequence"),
              let leases = row.integer("live_leases"),
              let bytes = row.integer("live_reservation_bytes") else {
            throw StateStoreError.notFound("run \(id)")
        }
        return RunSnapshot(
            id: identifier, vmID: vmID, bootSpecGeneration: generation,
            ownerInstanceID: owner,
            ownerPID: try row.integer("owner_pid").map {
                guard let value = Int32(exactly: $0) else {
                    throw StateStoreError.sqlite(code: 20, message: "invalid owner PID")
                }
                return value
            },
            ownerStartIdentity: row.text("owner_start_identity"),
            appliedNetworkSpecGeneration: row.integer("applied_network_spec_generation"),
            terminationConfirmedAt: row.text("termination_confirmed_at"),
            lastIngestedSequence: highWater, liveLeaseCount: leases,
            liveReservationBytes: bytes)
    }

    private func artifactRecord(_ row: [String: SQLiteValue]) throws -> ArtifactRecord {
        guard let digest = row.text("digest"), let kind = row.text("kind"),
              let relativePath = row.text("relative_path"),
              let logicalBytes = row.integer("logical_bytes"),
              let verifiedAt = row.text("verified_at") else {
            throw StateStoreError.sqlite(code: 20, message: "invalid artifact row")
        }
        return ArtifactRecord(
            digest: digest, kind: kind, relativePath: relativePath,
            logicalBytes: logicalBytes, verifiedAt: verifiedAt)
    }

    private func validateDiskCreation(_ request: DiskCreation) throws {
        try requireNonempty([request.id, request.relativePath])
        guard request.capacityBytes > 0 else {
            throw StateStoreError.invalidInput("disk capacity must be positive")
        }
        switch request.kind {
        case .writable where request.vmID == nil:
            throw StateStoreError.invalidInput("writable disk requires vmID")
        case .volume where request.vmID != nil || request.name == nil:
            throw StateStoreError.invalidInput("volume requires name and no vmID")
        default: break
        }
    }

    private func diskSnapshot(_ row: [String: SQLiteValue]) throws -> DiskSnapshot {
        guard let id = row.text("id"), let rawKind = row.text("kind"),
              let kind = DiskKind(rawValue: rawKind),
              let relativePath = row.text("relative_path"),
              let capacity = row.integer("capacity_bytes"),
              let rawState = row.text("state"), let state = DiskState(rawValue: rawState),
              let liveLeases = row.integer("live_leases") else {
            throw StateStoreError.sqlite(code: 20, message: "invalid disk row")
        }
        let attachmentRows = try database.rows(
            """
            SELECT vm_id,destination,read_only FROM disk_attachments
            WHERE disk_id=? ORDER BY vm_id,destination;
            """, [.text(id)])
        let attachments = try attachmentRows.map { attachment -> DiskAttachmentSnapshot in
            guard let vmID = attachment.text("vm_id"),
                  let destination = attachment.text("destination"),
                  let readOnly = attachment.integer("read_only") else {
                throw StateStoreError.sqlite(code: 20, message: "invalid disk attachment row")
            }
            return DiskAttachmentSnapshot(
                vmID: vmID, destination: destination, readOnly: readOnly == 1)
        }
        return DiskSnapshot(
            id: id, kind: kind, name: row.text("name"), vmID: row.text("vm_id"),
            relativePath: relativePath, fileIdentity: row.text("file_identity"),
            capacityBytes: capacity, state: state, operationID: row.text("operation_id"),
            liveLeaseCount: Int(liveLeases), attachments: attachments)
    }

    private func crashIfRequested(_ point: StoreFaultPoint) {
        if testing.faultPoint == point { LibC.exit(86) }
        FaultPoints.hit("store." + point.rawValue)  // S04A1: the real daemon's test builds
    }

    private static func migrate(
        database: SQLiteConnection, root: URL, backupDirectory: URL,
        preexisting: Bool, testing: StateStoreTestingOptions
    ) throws {
        let version = Int(try database.scalarInt("PRAGMA user_version;"))
        if version > supportedSchemaVersion {
            throw StateStoreError.unsupportedDowngrade(
                found: version, supported: supportedSchemaVersion)
        }
        guard version < supportedSchemaVersion else {
            guard try database.scalarText("PRAGMA integrity_check;") == "ok",
                  try database.rows("PRAGMA foreign_key_check;").isEmpty else {
                throw StateStoreError.migrationFailed("installed database failed integrity")
            }
            return
        }
        if preexisting {
            try FileManager.default.createDirectory(
                at: backupDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try requireOwnedDirectory(backupDirectory)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: backupDirectory.path)
            let backup = backupDirectory.appendingPathComponent(
                "pre-v\(version + 1)-\(UUID().uuidString.lowercased()).sqlite3")
            try database.backup(to: backup)
            guard chmod(backup.path, 0o600) == 0 else {
                throw StateStoreError.sqlite(code: errno, message: "secure backup permissions")
            }
            try syncDirectory(backupDirectory)
        }
        var current = version
        while current < supportedSchemaVersion {
            let next = current + 1
            if current == 0 {
                let existingTables = try database.scalarInt(
                    "SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';")
                guard existingTables == 0 else {
                    throw StateStoreError.migrationFailed(
                        "unversioned database contains unknown tables")
                }
            }
            guard let source = StateMigrations.sql[next] else {
                throw StateStoreError.migrationFailed(
                    "bundled state-v\(next).sql missing")
            }
            let migration = source.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("PRAGMA ") }
                .joined(separator: "\n")
            try database.transaction {
                try database.executeScript(migration)
                if testing.faultPoint == .afterMigrationDDLBeforeCommit { LibC.exit(86) }
                try database.executeScript("PRAGMA user_version = \(next);")
            }
            current = next
        }
        guard try database.scalarText("PRAGMA integrity_check;") == "ok",
              try database.rows("PRAGMA foreign_key_check;").isEmpty else {
            throw StateStoreError.migrationFailed("migrated database failed integrity")
        }
    }

    private static func ensureEmergencyReserve(at url: URL, byteCount: Int) throws {
        guard byteCount > 0 else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            try requireOwnedRegularFile(url)
            guard chmod(url.path, 0o600) == 0 else {
                throw StateStoreError.sqlite(code: errno, message: "secure emergency reserve")
            }
            return
        }
        let descriptor = open(
            url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { return }
            throw StateStoreError.sqlite(code: errno, message: "create emergency reserve")
        }
        defer { close(descriptor) }
        let block = [UInt8](repeating: 0, count: min(64 * 1024, byteCount))
        var remaining = byteCount
        while remaining > 0 {
            let amount = min(block.count, remaining)
            let written = block.withUnsafeBytes { write(descriptor, $0.baseAddress, amount) }
            guard written == amount else {
                throw StateStoreError.sqlite(code: errno, message: "write emergency reserve")
            }
            remaining -= amount
        }
        guard fsync(descriptor) == 0 else {
            throw StateStoreError.sqlite(code: errno, message: "sync emergency reserve")
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw StateStoreError.sqlite(code: errno, message: "open backup directory")
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw StateStoreError.sqlite(code: errno, message: "sync backup directory")
        }
    }

    private static func requireOwnedDirectory(_ url: URL) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFDIR,
              information.st_uid == geteuid() else {
            throw StateStoreError.invalidInput("state root must be an owned directory without symlink traversal")
        }
    }

    private static func requireOwnedRegularFile(_ url: URL) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFREG,
              information.st_uid == geteuid() else {
            throw StateStoreError.invalidInput("state file must be an owned regular file")
        }
    }

    private func decodeRuntimeUpdateIntent(
        operationID: String
    ) throws -> RuntimeUpdateIntentSnapshot {
        guard let row = try database.rows(
            "SELECT kind,result_json FROM operations WHERE id=?;",
            [.text(operationID)]).first,
              row.text("kind") == "runtime.update",
              let result = row.text("result_json"),
              let data = result.data(using: .utf8),
              let intent = try? JSONDecoder().decode(
                RuntimeUpdateIntentSnapshot.self, from: data),
              intent.schemaVersion == 1,
              intent.operationID == operationID else {
            throw StateStoreError.invalidInput("runtime update intent")
        }
        return intent
    }

    private func requireRuntimeUpdateState(vmID: String, state: String) throws {
        guard state == VMObservedState.stopped.rawValue
                || state == VMObservedState.failed.rawValue else {
            throw StateStoreError.invalidState(state)
        }
        let live = try database.scalarInt(
            """
            SELECT count(*) FROM runs r
            WHERE r.vm_id=? AND (
              r.termination_confirmed_at IS NULL OR
              EXISTS (SELECT 1 FROM leases l WHERE l.run_id=r.id AND l.released_at IS NULL) OR
              EXISTS (SELECT 1 FROM reservations q
                      WHERE q.run_id=r.id AND q.released_at IS NULL)
            );
            """, [.text(vmID)])
        guard live == 0 else { throw StateStoreError.invalidState(state) }
    }

    private func runtimeArtifactExists(_ digest: String) throws -> Bool {
        try database.scalarInt(
            "SELECT count(*) FROM artifacts WHERE digest=? AND kind='runtime-bundle';",
            [.text(digest)]) == 1
    }

    private func pinRuntimeSpecIfRegistered(
        digest: String, vmID: String, generation: Int64
    ) throws {
        try database.execute(
            """
            INSERT OR IGNORE INTO artifact_refs(digest,owner_kind,owner_id)
            SELECT digest,'vm_spec',? FROM artifacts
            WHERE digest=? AND kind='runtime-bundle';
            """, [.text("\(vmID):\(generation)"), .text(digest)])
    }

    private func canonicalObjectData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        _ = try CanonicalJSON.objectString(data)
        return data
    }

    private static func replacingRuntimeDigest(
        in normalizedJSON: String, with digest: String
    ) throws -> String {
        let document: StrictJSONDocument
        do {
            document = try StrictJSONDocument.parse(Data(normalizedJSON.utf8))
        } catch {
            throw StateStoreError.invalidInput("stored VM spec is invalid")
        }
        guard case .object(var root) = document.root else {
            throw StateStoreError.invalidInput("stored VM spec is not an object")
        }
        root["runtime"] = .object(["bundleDigest": .string(digest)])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(JSONNode.object(root)), as: UTF8.self)
    }

    private static func validSHA256Digest(_ value: String) -> Bool {
        guard value.utf8.count == 71, value.hasPrefix("sha256:") else { return false }
        return value.dropFirst(7).utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    func requireNonempty(_ values: [String]) throws {
        guard values.allSatisfy({ !$0.isEmpty }) else {
            throw StateStoreError.invalidInput("required string is empty")
        }
    }

    private func validateFixedCode(_ value: String) throws {
        guard value.utf8.count <= 64,
              value.utf8.allSatisfy({
                  ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 95
              }) else {
            throw StateStoreError.invalidInput("invalid fixed error code")
        }
    }

    private func validateCapacity(_ capacity: AdmissionCapacity) throws {
        guard capacity.physicalMemoryBytes > 0,
              capacity.memoryReserveBytes >= 0,
              capacity.memoryReserveBytes <= capacity.physicalMemoryBytes,
              capacity.filesystemCapacityBytes > 0,
              capacity.filesystemAvailableBytes >= 0,
              capacity.filesystemAvailableBytes <= capacity.filesystemCapacityBytes,
              capacity.diskReserveBytes >= 0,
              capacity.diskReserveBytes <= capacity.filesystemCapacityBytes else {
            throw StateStoreError.invalidInput("invalid admission capacity")
        }
    }

    private func reservationBytes(
        _ reservations: [RunReservation], kind: ReservationKind
    ) throws -> Int64 {
        let matches = reservations.filter { $0.kind == kind }
        guard matches.count == 1 else {
            throw StateStoreError.invalidInput(
                "admitted run requires exactly one \(kind.rawValue) reservation")
        }
        guard matches[0].bytes >= 0 else {
            throw StateStoreError.invalidInput("reservation bytes must be nonnegative")
        }
        return matches[0].bytes
    }

    private func checkedAdd(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw StateStoreError.arithmeticOverflow }
        return result
    }

    private func optional(_ value: String?) -> SQLiteValue {
        value.map(SQLiteValue.text) ?? .null
    }
}
