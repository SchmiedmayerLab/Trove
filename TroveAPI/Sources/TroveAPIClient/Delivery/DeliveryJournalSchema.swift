//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import TroveAPITypes


#if canImport(Darwin)
import Darwin


#elseif canImport(Glibc)
import Glibc


#endif


enum DeliveryJournalSchema {
    private struct Identity: Encodable {
        let scope: DeliveryScope
        let contract: String
    }

    // The confirmed session contains fixed identifiers, a bounded language tag and up to three timestamps.
    static let taskConfirmationBytes = 1024
    static let maximumPayloadBytes = EventSubmissionLimits.maximumEventBytes
    static let legacyMinimumDatabaseBytes = 136 * 1024
    // New files use 4 KiB pages. Allow for schema pages, the stop reservation and an identity
    // with four 2,048-byte fields whose JSON escaping can expand each byte sixfold.
    static let minimumDatabaseBytes = 368 * 1024
    static let maximumStops = 4096
    // One UUID revision, an overflow flag and a JSON UUID array (39 bytes per element), including room for [].
    static let stopReservationBytes = 37 + 39 * maximumStops + 2
    static let collectionRevisionSQL = """
        coalesce(CAST(nullif(substr(collection_stop.content, 1, 36), zeroblob(36)) AS TEXT), collection_state.revision)
        """
    private static let offlineSessionVersion: Int64 = 23
    private static let taskOutcomeVersion: Int64 = 24
    private static let inactiveSourceVersion: Int64 = 25
    private static let omissionVersion: Int64 = 26
    private static let legacyOmissionIdentityVersion: Int64 = 27
    static let version: Int64 = 28
    static let maximumConsentMetadataBytes = 1_048_576

    static func checkByteLimit(_ database: DeliverySQLite, maximumBytes: Int) throws {
        let sizes = try database.query("""
            SELECT
                (SELECT coalesce(sum(coalesce(length(payload), 0) + length(targets)), 0) FROM delivery)
                + (SELECT coalesce(sum(coalesce(length(privacy_key), 0)
                    + length(installation_credential) + coalesce(length(binding), 0)
                    + coalesce(length(collection_consents), 0)), 0) FROM source_state)
                + (SELECT coalesce(sum(length(definition) + coalesce(length(cursor), 0)
                    + coalesce(length(conversion_instant), 0)), 0) FROM acquisition_query)
                + (SELECT count(*) * 80 FROM deletion_detection)
                + (SELECT count(*) * 144 FROM healthkit_record_conversion)
                + (SELECT coalesce(sum(length(content)), 0) FROM collection_state)
                + (SELECT coalesce(sum(256 + length(relative_path)), 0) FROM recording_file)
                + (SELECT coalesce(sum(length(declaration) + 64 + coalesce(length(registration), 0) + coalesce(length(receipt), 0)), 0)
                    FROM recording_transfer)
                + (SELECT coalesce(sum(length(content) + length(source_type_identifier) + length(device_product_type)
                    + length(coordinate) + 192), 0) FROM sensorkit_batch_evidence)
                + (SELECT count(*) * 96 FROM sensorkit_recording_slice)
                + (SELECT coalesce(sum(length(instruction) + 80), 0) FROM native_collection_reconciliation)
                + (SELECT coalesce(sum(length(content) + 160), 0) FROM task_session)
                + (SELECT coalesce(sum(length(command) + length(confirmation) + 208), 0) FROM task_outcome_outbox)
                + (SELECT coalesce(sum(length(content) + 80), 0) FROM task_outcome_response)
                + (SELECT coalesce(sum(length(content) + 160), 0) FROM collection_omission)
                + (SELECT coalesce(sum(length(evidence) + length(pdf) + 144), 0) FROM pending_consent)
            """) { sqlite3_column_int64($0, 0) }
        guard let size = sizes.first, size <= maximumBytes else { throw DeliveryJournalError.capacityExceeded }
    }

    /// Journal sidecars inherit the private containing directory's protection and backup exclusion.
    static func checkProtection(of url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let isDirectory = attributes[.type] as? FileAttributeType == .typeDirectory
        let isFile = attributes[.type] as? FileAttributeType == .typeRegular
        guard isDirectory || isFile,
              attributes[.ownerAccountID] as? Int == Int(geteuid()),
              attributes[.posixPermissions] as? Int == (isDirectory ? 0o700 : 0o600),
              isDirectory || attributes[.referenceCount] as? Int == 1 else {
            throw DeliveryJournalError.unsafeStorage
        }
        #if canImport(Darwin)
        // Extended ACLs can grant access beyond mode bits. Inspect presence directly:
        // acl_get_link_np reports ENOENT for both absent ACLs and missing paths.
        guard let security = filesec_init() else { throw DeliveryJournalError.unsafeStorage }
        defer { filesec_free(security) }
        var metadata = stat()
        var present: Int32 = 1
        guard url.path.withCString({ lstatx_np($0, &metadata, security) }) == 0,
              filesec_query_property(security, FILESEC_ACL, &present) == 0, present == 0 else {
            throw DeliveryJournalError.unsafeStorage
        }
        #endif
        #if os(iOS) || os(watchOS) || os(visionOS)
        #if !targetEnvironment(simulator)
        // Simulator storage uses the host filesystem and does not report iOS protection classes.
        // Device builds must verify protection; simulator tests cannot establish this guarantee.
        guard attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication else {
            throw DeliveryJournalError.invalidConfiguration
        }
        #endif
        let directory = isDirectory ? url : url.deletingLastPathComponent()
        guard try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw DeliveryJournalError.invalidConfiguration
        }
        #endif
    }

    static func open<Contract: DeliveryContract>(
        url: URL,
        scope: DeliveryScope,
        contract: Contract.Type,
        create: Bool,
        limits: (databaseBytes: Int, contentBytes: Int)
    ) throws -> DeliverySQLite {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let scopeBytes = try encoder.encode(Identity(scope: scope, contract: Contract.identifier))
        func validate(_ connection: DeliverySQLite) throws -> (version: Int64, omissionOnly: Bool) {
            let format = try validateExisting(connection, scopeBytes: scopeBytes)
            if format.version == offlineSessionVersion {
                try validateFormat23(connection, scope: scope, omissionOnly: format.omissionOnly)
                try DeliveryJournal<Contract>.validateLegacySources(in: connection, scope: scope)
            }
            return format
        }

        let database = try DeliverySQLite(url: url)
        let reader = try create ? nil : DeliverySQLite(url: url, readOnly: true)
        defer { reader?.close() }
        // A writable first read can recover and unlink a hot journal. The read-only snapshot
        // stays locked until the writable transaction has reserved the same database.
        let priorVersion = try reader.map { reader in
            try database.inspectBeforeFirstRead {
                try reader.beginJournalInspection()
                return try validate(reader).version
            }
        } ?? version
        try database.enableCurrentJournalAccess()
        try configureConnection(database, create: create, maximumBytes: limits.databaseBytes)
        if create {
            try database.transaction {
                for statement in statements + upgrades.flatMap(\.statements) { try database.execute(statement) }
                try database.execute("INSERT INTO journal_identity(id, scope) VALUES (1, ?)", [.blob(scopeBytes)])
                try database.execute("PRAGMA user_version = \(Self.version)")
            }
        } else if priorVersion < version {
            do {
                try database.transaction {
                    reader?.close()
                    try upgrade(database, from: validate(database), maximumBytes: limits.contentBytes)
                }
            } catch let failure as DeliverySQLite.Failure where failure.code == SQLITE_FULL {
                throw DeliveryJournalError.capacityExceeded
            }
        }
        return database
    }

    private static func configureConnection(_ database: DeliverySQLite, create: Bool, maximumBytes: Int) throws {
        if create { try database.execute("PRAGMA page_size = 4096") }
        let journalMode = try database.query(create ? "PRAGMA journal_mode = DELETE" : "PRAGMA journal_mode") { try DeliverySQLite.text($0, 0) }
        guard journalMode == ["delete"] else { throw DeliveryJournalError.invalidConfiguration }
        try database.execute("PRAGMA synchronous = EXTRA")
        try database.execute("PRAGMA foreign_keys = ON")
        try database.execute("PRAGMA secure_delete = ON")
        try database.execute("PRAGMA temp_store = MEMORY")
        #if canImport(Darwin)
        try database.execute("PRAGMA fullfsync = ON")
        guard try database.query("PRAGMA fullfsync", read: { sqlite3_column_int64($0, 0) }) == [1] else {
            throw DeliveryJournalError.invalidConfiguration
        }
        #endif
        guard try database.query("PRAGMA synchronous", read: { sqlite3_column_int64($0, 0) }) == [3],
              try database.query("PRAGMA foreign_keys", read: { sqlite3_column_int64($0, 0) }) == [1] else {
            throw DeliveryJournalError.invalidConfiguration
        }
        guard let pageSize = try database.query("PRAGMA page_size", read: { sqlite3_column_int64($0, 0) }).first, pageSize > 0 else {
            throw DeliveryJournalError.corruptJournal
        }
        guard !create || pageSize == 4096 else { throw DeliveryJournalError.invalidConfiguration }
        let maximumPages = Int64(maximumBytes) / pageSize
        // Only a checked integer derived from configuration is interpolated into this pragma.
        let acceptedPages = try database.query("PRAGMA max_page_count = \(maximumPages)") { sqlite3_column_int64($0, 0) }
        guard acceptedPages == [maximumPages] else { throw DeliveryJournalError.capacityExceeded }
    }

    private static func upgrade(_ database: DeliverySQLite, from current: (version: Int64, omissionOnly: Bool), maximumBytes: Int) throws {
        guard current.version < version else {
            return
        }
        let firstUpgrade = current.omissionOnly ? offlineSessionVersion : current.version + 1
        for upgrade in upgrades where upgrade.version >= firstUpgrade && !(current.omissionOnly && upgrade.version == omissionVersion) {
            for statement in upgrade.statements { try database.execute(statement) }
        }
        if current.omissionOnly || current.version == omissionVersion {
            try preserveLegacyOmissionIdentities(database)
        }
        if current.omissionOnly {
            try fenceOmissionOnlyClient(database)
        }
        try checkByteLimit(database, maximumBytes: maximumBytes)
        try database.execute("PRAGMA user_version = \(Self.version)")
    }

    private static func validateExisting(_ database: DeliverySQLite, scopeBytes: Data) throws -> (version: Int64, omissionOnly: Bool) {
        let storedVersion = try database.query("PRAGMA user_version") { sqlite3_column_int64($0, 0) }
        // The unshipped formats 21 and 22 have different task and account-characteristic layouts.
        guard storedVersion.count == 1, let prior = storedVersion.first,
              (17...20).contains(prior) || (offlineSessionVersion...version).contains(prior) else {
            throw DeliveryJournalError.unsupportedFormat
        }
        let omissionOnly = try prior == offlineSessionVersion && usesOmissionOnlySchema(database)
        let stored = try database.query("SELECT scope FROM journal_identity WHERE id = 1") { try DeliverySQLite.blob($0, 0) }
        guard stored == [scopeBytes] else { throw DeliveryJournalError.wrongScope }
        return (prior, omissionOnly)
    }

    private static func usesOmissionOnlySchema(_ database: DeliverySQLite) throws -> Bool {
        // Two format-23 journals share the format-20 base. Compare their authored DDL, including
        // constraints and indexes, so a partial layout or a mix of both cannot select a migration.
        let schema = try database.query("""
            SELECT sql FROM main.sqlite_schema WHERE sql IS NOT NULL AND name NOT GLOB 'sqlite_*'
            """) { try DeliverySQLite.text($0, 0) }
        let common = Set(statements + replayStatements + sliceStatements + reconciliationStatements)
        let tablesAndIndexes = Set(schema)
        if tablesAndIndexes == common.union(omissionStatements) {
            return true
        }
        guard tablesAndIndexes == common.union(offlineSessionTables) else { throw DeliveryJournalError.unsupportedFormat }
        return false
    }
}


extension DeliveryJournalSchema {
    /// A new journal applies every additive schema change in version order.
    private static let upgrades: [(version: Int64, statements: [String])] = [
        (18, replayStatements), (19, sliceStatements), (20, reconciliationStatements),
        (offlineSessionVersion, offlineSessionTables + [initializeStopReservation]), (taskOutcomeVersion, taskOutcomeStatements),
        (inactiveSourceVersion, inactiveSourceStatements), (omissionVersion, omissionStatements),
        (legacyOmissionIdentityVersion, legacyOmissionIdentityStatements), (version, pendingConsentStatements)
    ]

    // Only the upgrade inserts aliases. They survive queue acknowledgement so reconciliation can reuse them.
    private static let legacyOmissionIdentityStatements = [
        """
        CREATE TABLE legacy_omission_identity (
            evidence_id TEXT NOT NULL CHECK (length(evidence_id) = 36),
            submission_id TEXT NOT NULL CHECK (length(submission_id) = 36),
            PRIMARY KEY (evidence_id, submission_id)
        ) STRICT, WITHOUT ROWID
        """
    ]

    private static let inactiveSourceStatements = [
        "ALTER TABLE source_state ADD COLUMN inactive INTEGER NOT NULL DEFAULT 0 CHECK (inactive IN (0, 1))",
        // Materialize 0 in existing records so marking 1 later does not grow a row at the page limit.
        "UPDATE source_state SET inactive = 0"
    ]

    private static let pendingConsentStatements = [
        """
        CREATE TABLE pending_consent (
            enrollment_id TEXT PRIMARY KEY NOT NULL CHECK (length(enrollment_id) = 36),
            command_id TEXT NOT NULL CHECK (length(command_id) = 36),
            evidence BLOB NOT NULL CHECK (length(evidence) BETWEEN 1 AND \(maximumConsentMetadataBytes)),
            pdf BLOB NOT NULL CHECK (length(pdf) BETWEEN 1 AND \(PendingConsentCommand.maximumPDFBytes))
        ) STRICT, WITHOUT ROWID
        """
    ]

    private static let taskOutcomeStatements = [
        """
        CREATE TABLE task_outcome_outbox (
            task_id TEXT UNIQUE NOT NULL REFERENCES task_session(task_id) ON DELETE RESTRICT,
            command BLOB NOT NULL CHECK (length(command) > 0),
            confirmation BLOB NOT NULL DEFAULT (zeroblob(\(taskConfirmationBytes)))
                CHECK (length(confirmation) = \(taskConfirmationBytes)),
            acknowledgement BLOB NOT NULL DEFAULT (zeroblob(68)) CHECK (length(acknowledgement) = 68),
            superseded INTEGER NOT NULL DEFAULT 0 CHECK (superseded IN (0, 1)),
            CHECK (acknowledgement = zeroblob(68) OR (superseded = 0 AND confirmation <> zeroblob(\(taskConfirmationBytes))))
        ) STRICT
        """,
        // The immutable response can span overflow pages. Updating an acknowledgement never rewrites those pages.
        """
        CREATE TABLE task_outcome_response (
            task_id TEXT PRIMARY KEY NOT NULL REFERENCES task_outcome_outbox(task_id) ON DELETE RESTRICT,
            content BLOB NOT NULL CHECK (length(content) BETWEEN 1 AND \(maximumPayloadBytes))
        ) STRICT, WITHOUT ROWID
        """
    ]

    private static let initializeStopReservation = "INSERT INTO collection_stop(id, content) VALUES (1, zeroblob(\(stopReservationBytes)))"

    private static let offlineSessionTables = [
        """
        CREATE TABLE task_session (
            task_id TEXT PRIMARY KEY NOT NULL CHECK (length(task_id) = 64),
            enrollment_id TEXT NOT NULL CHECK (length(enrollment_id) = 36),
            content BLOB NOT NULL CHECK (length(content) > 0)
        ) STRICT, WITHOUT ROWID
        """,
        """
        CREATE TABLE collection_stop (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            content BLOB NOT NULL CHECK (length(content) = \(stopReservationBytes))
        ) STRICT
        """
    ]

    /// Omission entries: source records collection refused or kept with omitted fields, awaiting upload.
    private static let omissionStatements = [
        """
        CREATE TABLE collection_omission (
            id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36),
            source_id TEXT NOT NULL REFERENCES source_state(source_id),
            content BLOB NOT NULL CHECK (length(content) BETWEEN 1 AND 32768),
            content_sha256 TEXT NOT NULL CHECK (length(content_sha256) = 64),
            attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 1000000),
            retry_after REAL NOT NULL DEFAULT 0 CHECK (retry_after BETWEEN 0 AND 253402300799),
            blocked BLOB CHECK (blocked IS NULL OR length(blocked) BETWEEN 1 AND 128),
            UNIQUE (source_id, content_sha256)
        ) STRICT
        """
    ]

    private static let reconciliationStatements = [
        """
        CREATE TABLE native_collection_reconciliation (
            id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36) REFERENCES acquisition_query(id) ON DELETE RESTRICT,
            instruction BLOB NOT NULL CHECK (length(instruction) BETWEEN 1 AND 16384),
            server_acknowledged INTEGER NOT NULL DEFAULT 0 CHECK (server_acknowledged IN (0, 1))
        ) STRICT
        """
    ]

    private static let sliceStatements = [
        """
        CREATE TABLE sensorkit_recording_slice (
            batch_id INTEGER NOT NULL REFERENCES sensorkit_batch_evidence(id),
            row_start INTEGER NOT NULL CHECK (row_start >= 0),
            row_end INTEGER NOT NULL CHECK (row_end > row_start AND row_end <= 2147483647),
            source_record_id TEXT NOT NULL CHECK (length(source_record_id) = 36),
            sha256 BLOB NOT NULL CHECK (length(sha256) = 32),
            PRIMARY KEY(batch_id, row_start),
            UNIQUE(source_record_id)
        ) STRICT
        """
    ]

    private static let replayStatements = [
        """
        CREATE TABLE sensorkit_batch_evidence (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_id TEXT NOT NULL REFERENCES source_state(source_id),
            source_type_identifier TEXT NOT NULL CHECK (length(source_type_identifier) BETWEEN 1 AND 512),
            device_product_type TEXT NOT NULL CHECK (length(device_product_type) BETWEEN 1 AND 256),
            coordinate TEXT NOT NULL CHECK (length(coordinate) BETWEEN 1 AND 1024),
            effective_start REAL NOT NULL,
            effective_end REAL NOT NULL CHECK (effective_end >= effective_start),
            content BLOB NOT NULL CHECK (length(content) BETWEEN 1 AND 131072),
            sha256 TEXT NOT NULL CHECK (length(sha256) = 64),
            staged_authority TEXT CHECK (staged_authority IS NULL OR length(staged_authority) = 64),
            UNIQUE (source_id, source_type_identifier, device_product_type, coordinate)
        ) STRICT
        """,
        "CREATE INDEX sensorkit_evidence_window ON sensorkit_batch_evidence(source_id, source_type_identifier, effective_start, effective_end)"
    ]

    private static let statements = [
        """
        CREATE TABLE collection_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            revision TEXT NOT NULL CHECK (length(revision) = 36),
            content BLOB NOT NULL CHECK (length(content) BETWEEN 1 AND 4194304)
        ) STRICT
        """,
        "CREATE TABLE journal_identity (id INTEGER PRIMARY KEY CHECK (id = 1), scope BLOB NOT NULL) STRICT",
        """
        CREATE TABLE source_state (
            local_id TEXT PRIMARY KEY NOT NULL CHECK (length(local_id) = 36),
            source_id TEXT UNIQUE,
            producer_system TEXT,
            privacy_key BLOB CHECK (privacy_key IS NULL OR length(privacy_key) = 32),
            installation_credential BLOB NOT NULL CHECK (length(installation_credential) = 32),
            binding BLOB CHECK (binding IS NULL OR length(binding) BETWEEN 1 AND 16384),
            next_sequence INTEGER NOT NULL CHECK (next_sequence > 0),
            collection_consents BLOB CHECK (collection_consents IS NULL OR length(collection_consents) BETWEEN 1 AND 8388608),
            query_sweep_start INTEGER CHECK (query_sweep_start IS NULL OR query_sweep_start >= 0),
            CHECK ((source_id IS NULL AND producer_system IS NULL AND binding IS NULL AND next_sequence = 1)
                OR (source_id IS NOT NULL AND length(source_id) = 36 AND producer_system IS NOT NULL
                    AND length(producer_system) BETWEEN 1 AND 512 AND binding IS NOT NULL))
        ) STRICT
        """,
        """
        CREATE TABLE delivery (
            id TEXT PRIMARY KEY NOT NULL,
            source_id TEXT NOT NULL REFERENCES source_state(source_id),
            sequence INTEGER NOT NULL CHECK (sequence > 0),
            event_system TEXT NOT NULL CHECK (length(event_system) BETWEEN 1 AND 512),
            event_value TEXT NOT NULL CHECK (length(event_value) BETWEEN 1 AND 512),
            payload BLOB,
            targets BLOB NOT NULL CHECK (length(targets) BETWEEN 1 AND 524288),
            payload_digest TEXT NOT NULL CHECK (length(payload_digest) = 64),
            target_digest TEXT NOT NULL CHECK (length(target_digest) = 64),
            node_count INTEGER NOT NULL CHECK (node_count BETWEEN 1 AND 512),
            attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 1000000),
            retry_after REAL NOT NULL DEFAULT 0 CHECK (retry_after BETWEEN 0 AND 253402300799),
            blocked BLOB CHECK (blocked IS NULL OR length(blocked) BETWEEN 1 AND 128),
            receipt BLOB CHECK (receipt IS NULL OR length(receipt) BETWEEN 1 AND 8192),
            UNIQUE (source_id, sequence),
            UNIQUE (source_id, event_system, event_value, payload_digest, target_digest),
            CHECK ((payload IS NOT NULL AND length(payload) BETWEEN 1 AND \(maximumPayloadBytes) AND receipt IS NULL)
                OR (payload IS NULL AND receipt IS NOT NULL AND blocked IS NULL AND retry_after = 0))
        ) STRICT
        """,
        """
        CREATE TABLE recording_file (
            id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36),
            source_id TEXT NOT NULL REFERENCES source_state(source_id),
            delivery_id TEXT REFERENCES delivery(id),
            relative_path TEXT NOT NULL CHECK (length(relative_path) BETWEEN 1 AND 512),
            device TEXT NOT NULL CHECK (length(device) BETWEEN 1 AND 20),
            inode TEXT NOT NULL CHECK (length(inode) BETWEEN 1 AND 20),
            byte_count INTEGER NOT NULL CHECK (byte_count BETWEEN 1 AND 2147483647),
            sha256 TEXT CHECK (sha256 IS NULL OR length(sha256) = 64),
            state TEXT NOT NULL CHECK (state IN ('reserved', 'attached', 'retired', 'deleted')),
            UNIQUE (delivery_id, relative_path),
            CHECK ((state = 'reserved' AND delivery_id IS NULL AND sha256 IS NULL)
                OR (state = 'attached' AND delivery_id IS NOT NULL AND sha256 IS NOT NULL)
                OR (state IN ('retired', 'deleted') AND (delivery_id IS NULL OR sha256 IS NOT NULL)))
        ) STRICT
        """,
        """
        CREATE TABLE recording_transfer (
            recording_id TEXT PRIMARY KEY NOT NULL REFERENCES recording_file(id) ON DELETE CASCADE,
            declaration BLOB NOT NULL CHECK (length(declaration) BETWEEN 1 AND 65536),
            declaration_sha256 TEXT NOT NULL CHECK (length(declaration_sha256) = 64),
            registration BLOB CHECK (registration IS NULL OR length(registration) BETWEEN 1 AND 4096),
            receipt BLOB CHECK (receipt IS NULL OR length(receipt) BETWEEN 1 AND 4096)
        ) STRICT
        """,
        """
        CREATE TABLE acquisition_query (
            id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36),
            local_id TEXT NOT NULL REFERENCES source_state(local_id),
            definition BLOB NOT NULL CHECK (length(definition) BETWEEN 1 AND 16384),
            checkpoint_revision TEXT NOT NULL CHECK (length(checkpoint_revision) = 36),
            cursor BLOB CHECK (cursor IS NULL OR length(cursor) BETWEEN 1 AND 65536),
            conversion_instant BLOB CHECK (conversion_instant IS NULL OR length(conversion_instant) BETWEEN 1 AND 128),
            last_served INTEGER NOT NULL DEFAULT 0 CHECK (last_served >= 0),
            query_exhausted INTEGER NOT NULL DEFAULT 0 CHECK (query_exhausted IN (0, 1))
        ) STRICT
        """,
        """
        CREATE TABLE healthkit_record_conversion (
            source_id TEXT NOT NULL REFERENCES source_state(source_id),
            record_id TEXT NOT NULL CHECK (length(record_id) = 36),
            configuration TEXT NOT NULL CHECK (length(configuration) = 64),
            recorded_at REAL NOT NULL CHECK (recorded_at BETWEEN 0 AND 253402300799),
            PRIMARY KEY (source_id, record_id, configuration)
        ) STRICT
        """,
        """
        CREATE TABLE deletion_detection (
            query_id TEXT NOT NULL REFERENCES acquisition_query(id),
            record_id TEXT NOT NULL CHECK (length(record_id) = 36),
            detected_at REAL NOT NULL CHECK (detected_at BETWEEN 0 AND 253402300799),
            PRIMARY KEY (query_id, record_id)
        ) STRICT
        """
    ]
}
