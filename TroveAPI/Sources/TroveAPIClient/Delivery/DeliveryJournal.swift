//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation


/// Account-scoped query-checkpoint, staging and custody transactions. Does not perform queries or networking.
public actor DeliveryJournal<Contract: DeliveryContract> {
    /// Immutable account and backend binding.
    public typealias Scope = DeliveryScope

    /// Journal state, protection and capacity failures.
    public typealias JournalError = DeliveryJournalError

    public struct Limits: Sendable {
        public var maximumPayloadBytes: Int
        public var maximumBytes: Int
        public var maximumEvents: Int
        public var maximumQueries: Int
        public var maximumDatabaseBytes: Int
        public var maximumRecordingBytes: Int
        public var maximumPendingRecordingBytes: Int
        public var maximumRecordingFiles: Int
        /// Retained omission entries awaiting upload; reaching it refuses staging, like the event limit.
        public var maximumOmissions: Int

        public init(
            maximumPayloadBytes: Int = 4 * 1024 * 1024,
            maximumBytes: Int = 64 * 1024 * 1024,
            maximumEvents: Int = 2048,
            maximumQueries: Int = 2048,
            maximumDatabaseBytes: Int = 128 * 1024 * 1024,
            maximumRecordingBytes: Int = 128 * 1024 * 1024,
            maximumPendingRecordingBytes: Int = 4 * 1024 * 1024 * 1024,
            maximumRecordingFiles: Int = 4096,
            maximumOmissions: Int = 4096
        ) {
            self.maximumPayloadBytes = maximumPayloadBytes
            self.maximumBytes = maximumBytes
            self.maximumEvents = maximumEvents
            self.maximumQueries = maximumQueries
            self.maximumDatabaseBytes = maximumDatabaseBytes
            self.maximumRecordingBytes = maximumRecordingBytes
            self.maximumPendingRecordingBytes = maximumPendingRecordingBytes
            self.maximumRecordingFiles = maximumRecordingFiles
            self.maximumOmissions = maximumOmissions
        }
    }

    public struct Payload: Sendable {
        public let bytes: Data
        public let targets: [Contract.Target]
        public let recordings: [DeliveryRecording]
        /// The latest instant that each target's consent window has to include. Nil for a record without a measurement.
        public let selectedAt: Date?

        public init(bytes: Data, targets: [Contract.Target], recordings: [DeliveryRecording] = [], selectedAt: Date? = nil) {
            (self.bytes, self.targets, self.recordings, self.selectedAt) = (bytes, targets, recordings, selectedAt)
        }
    }

    public struct Attempt: Sendable {
        public let deliveryID: UUID
        public let bytes: Data
        public let commitment: Contract.Commitment
        public let custodyWasUncertain: Bool
        public let attemptCount: Int
        public let recordings: [DeliveryRecordingReference]
    }

    public enum BlockReason: Codable, Sendable, Equatable {
        case rejected(statusCode: Int)
        case invalidReceipt
    }

    public enum DeliveryStatus: Sendable, Equatable {
        case pending
        case waiting(until: Date)
        case blocked(BlockReason)
        case delivered, removed // A drain reports `removed` when every study a record targets closed data collection.
    }

    public enum OpenMode: Sendable {
        case createNew
        case openExisting
    }

    let database: DeliverySQLite
    let recordingFiles: DeliveryFileStore
    let limits: Limits
    let validateSource: @Sendable (SourceSetup) throws -> Void
    let url: URL
    /// Immutable principal/backend binding used when constructing the authenticated drain.
    nonisolated public let scope: Scope

    /// Requires a private (0700) directory and owner-only (0600) files; never recreates missing journals or repairs unsafe permissions.
    public init(
        url: URL,
        scope: Scope,
        mode: OpenMode,
        limits: Limits = .init(),
        validateSource: @escaping @Sendable (SourceSetup) throws -> Void = { _ in }
    ) throws {
        guard url.isFileURL, !url.path.utf8.contains(0),
              [Contract.identifier, scope.backend, scope.issuer, scope.subject].allSatisfy({ (1...2048).contains($0.utf8.count) }) else {
            throw JournalError.invalidConfiguration
        }
        try limits.validate()
        let url = try DeliverySQLite.databaseURL(url)
        try DeliveryJournalSchema.checkProtection(of: url.deletingLastPathComponent())
        if mode == .createNew {
            // Exclusive creation; SQLite's OPEN_EXCLUSIVE flag does not provide this guarantee.
            #if os(iOS) || os(watchOS) || os(visionOS)
            try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try Data().write(to: url, options: .withoutOverwriting)
            #endif
            // The new file is still empty. Restrict access before SQLite writes any identity or event bytes.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try DeliveryJournalSchema.checkProtection(of: url)
        let database = try DeliveryJournalSchema.open(
            url: url, scope: scope, contract: Contract.self, create: mode == .createNew, maximumDatabaseBytes: limits.maximumDatabaseBytes
        )
        let recordingFiles = try DeliveryFileStore(directory: url.appendingPathExtension("recordings"), create: mode == .createNew)
        self.database = database
        self.recordingFiles = recordingFiles
        self.url = url
        self.validateSource = validateSource
        self.limits = limits
        self.scope = scope
    }

    /// Releases the connection; later operations fail instead of reopening implicitly.
    public func close() {
        database.close()
    }

    /// Backend-specific evidence joins payload custody before the checkpoint advances.
    func stage(
        from expected: Checkpoint,
        nextCursor: Data,
        payloads: [Payload],
        observedDeletions: [UUID] = [],
        queryExhausted: Bool = false,
        finalizingDeliveries: ([UUID]) throws -> Void
    ) throws -> [UUID] {
        try Task.checkCancellation()
        guard expected.scope == scope else { throw JournalError.wrongScope }
        guard (1...65_536).contains(nextCursor.count), payloads.count <= 128,
              observedDeletions.count <= 128 else { throw JournalError.invalidConfiguration }
        guard payloads.allSatisfy({ $0.bytes.count <= limits.maximumPayloadBytes }) else { throw JournalError.recordTooLarge }
        let reservations = try reserveRecordings(payloads, from: expected)
        return try database.transaction {
            let registered = try activeDeliverySource(expected.sourceID)
            try validateCheckpoint(expected)
            let source = try database.query(
                "SELECT next_sequence, producer_system FROM source_state WHERE source_id = ?", [.text(expected.sourceID.lowercase)]
            ) {
                (sqlite3_column_int64($0, 0), try DeliverySQLite.text($0, 1))
            }
            guard let (sequence, system) = source.first else { throw JournalError.unknownSource }
            let deliveryIDs = try stagePayloads(payloads, reservations: reservations, source: registered, sequence: sequence, system: system)
            try finalizingDeliveries(deliveryIDs)
            try retireDeletionDetections(observedDeletions, queryID: expected.queryID)
            let lastServed = try lastQuerySequence(for: expected.sourceID)
            guard lastServed < Int64.max else { throw JournalError.capacityExceeded }
            // Retire the conversion instant only after record bytes and the cursor are durable.
            try database.execute(
                """
                UPDATE acquisition_query SET cursor = ?, checkpoint_revision = ?, conversion_instant = NULL,
                    last_served = ?, query_exhausted = ? WHERE id = ?
                """,
                [
                    .blob(nextCursor), .text(UUID().lowercase), .integer(lastServed + 1),
                    .integer(queryExhausted ? 1 : 0), .text(expected.queryID.lowercase)
                ]
            )
            try checkByteLimit()
            try Task.checkCancellation()
            return deliveryIDs
        }
    }

    private func retireDeletionDetections(_ recordIDs: [UUID], queryID: UUID) throws {
        for id in recordIDs {
            try database.execute(
                "DELETE FROM deletion_detection WHERE query_id = ? AND record_id = ?", [.text(queryID.lowercase), .text(id.lowercase)]
            )
        }
    }

    /// Marks an attempt before any network request. Repeated preparation requires uncertain-custody recovery.
    public func prepareAttempt(_ id: UUID, at now: Date = .now) throws -> Attempt? {
        try Task.checkCancellation()
        guard now.timeIntervalSince1970.isFinite else { throw JournalError.invalidConfiguration }
        return try database.transaction {
            let status = try status(for: id)
            switch status {
            case .delivered, .blocked:
                return nil
            case .waiting(let deadline) where deadline > now:
                return nil
            default: break
            }
            let attempt = try loadAttempt(id)
            try database.execute("UPDATE delivery SET attempt_count = min(attempt_count + 1, 1000000) WHERE id = ?", [.text(id.lowercase)])
            return attempt
        }
    }

    /// Receipt persistence and payload removal share one transaction. The query cursor was committed with the payload.
    public func recordReceipt(_ receipt: Contract.Receipt, for id: UUID) throws {
        try database.transaction {
            if let existing = try storedReceipt(id) {
                guard existing == receipt else { throw JournalError.receiptConflict }
                return
            }
            try Contract.verify(receipt, against: Contract.metadata(for: loadAttempt(id).commitment))
            let bytes = try JSONEncoder().encode(receipt)
            try database.execute(
                "UPDATE delivery SET receipt = ?, payload = NULL, blocked = NULL, retry_after = 0 WHERE id = ?", [.blob(bytes), .text(id.lowercase)]
            )
            try database.execute("UPDATE recording_file SET state = 'retired' WHERE delivery_id = ? AND state = 'attached'", [.text(id.lowercase)])
        }
    }

    /// Returns retained custody evidence, including after reopening and payload removal.
    public func receipt(for id: UUID) throws -> Contract.Receipt? {
        try storedReceipt(id)
    }

    /// Returns a bounded list without loading event payloads into memory.
    public func pendingDeliveryIDs(limit: Int = 16) throws -> [UUID] {
        guard (1...128).contains(limit) else { throw JournalError.invalidConfiguration }
        return try database.query("SELECT id FROM delivery WHERE receipt IS NULL ORDER BY rowid LIMIT ?", [.integer(Int64(limit))]) {
            try Self.identifier($0, 0)
        }
    }
}


extension DeliveryJournal {
    /// Deletes only verified delivered rows. Query checkpoints and producer sequences are never reset.
    /// After pruning, callers must use server history rather than this bounded delivery queue for old receipts.
    @discardableResult
    public func pruneDelivered(limit: Int = 128) throws -> Int {
        guard (1...128).contains(limit) else { throw JournalError.invalidConfiguration }
        return try database.transaction {
            let ids = try database.query("""
                SELECT id FROM delivery WHERE receipt IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM recording_file WHERE delivery_id = delivery.id AND state != 'deleted')
                    ORDER BY rowid LIMIT ?
                """, [.integer(Int64(limit))]) {
                try Self.identifier($0, 0)
            }
            for id in ids {
                guard try storedReceipt(id) != nil else { throw JournalError.corruptJournal }
                try database.execute("DELETE FROM recording_file WHERE delivery_id = ? AND state = 'deleted'", [.text(id.lowercase)])
                try database.execute("DELETE FROM delivery WHERE id = ?", [.text(id.lowercase)])
            }
            return ids.count
        }
    }

    /// Selects ready events in insertion order; blocked work cannot starve a later source.
    public func readyDeliveryIDs(at now: Date, limit: Int = 16) throws -> [UUID] {
        guard (1...128).contains(limit), now.timeIntervalSince1970.isFinite else { throw JournalError.invalidConfiguration }
        return try database.query(
            "SELECT id FROM delivery WHERE receipt IS NULL AND blocked IS NULL AND retry_after <= ? ORDER BY rowid LIMIT ?",
            [.real(now.timeIntervalSince1970), .integer(Int64(limit))]
        ) { try Self.identifier($0, 0) }
    }

    /// Reports durable state without exposing payloads or server error messages.
    public func status(for id: UUID) throws -> DeliveryStatus {
        if try storedReceipt(id) != nil {
            return .delivered
        }
        let states = try database.query("SELECT blocked, retry_after FROM delivery WHERE id = ?", [.text(id.lowercase)]) { statement in
            if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                let reason = try JSONDecoder().decode(BlockReason.self, from: DeliverySQLite.blob(statement, 0))
                return DeliveryStatus.blocked(reason)
            }
            let deadline = sqlite3_column_double(statement, 1)
            guard deadline.isFinite else { throw JournalError.corruptJournal }
            return deadline == 0 ? .pending : .waiting(until: Date(timeIntervalSince1970: deadline))
        }
        guard let state = states.first else { throw JournalError.unknownDelivery }
        return state
    }

    /// Preserves retry timing across process launches without a background task or timer.
    public func deferRetry(_ id: UUID, until deadline: Date) throws {
        guard (0...253_402_300_799).contains(deadline.timeIntervalSince1970) else { throw JournalError.invalidConfiguration }
        try database.transaction {
            _ = try storedReceipt(id)
            try database.execute(
                "UPDATE delivery SET retry_after = ? WHERE id = ? AND receipt IS NULL AND blocked IS NULL",
                [.real(deadline.timeIntervalSince1970), .text(id.lowercase)]
            )
        }
    }

    /// Stops automatic retries while retaining original bytes and a bounded, non-sensitive reason.
    public func block(_ id: UUID, reason: BlockReason) throws {
        if case .rejected(let code) = reason, !(100...599).contains(code) { throw JournalError.invalidConfiguration }
        let bytes = try JSONEncoder().encode(reason)
        try database.transaction {
            _ = try storedReceipt(id)
            try database.execute(
                "UPDATE delivery SET blocked = ?, retry_after = 0 WHERE id = ? AND receipt IS NULL", [.blob(bytes), .text(id.lowercase)]
            )
        }
    }
}


extension DeliveryJournal {
    private func stagePayloads(
        _ payloads: [Payload], reservations: [[DeliveryFileStore.Reservation]], source: DeliverySource, sequence: Int64, system: String
    ) throws -> [UUID] {
        var deliveryIDs: [UUID] = []
        var nextSequence = sequence
        for (payloadIndex, payload) in payloads.enumerated() {
            try Task.checkCancellation()
            let commitment = try Contract.commitment(sourceID: source.id, originalBytes: payload.bytes, targets: payload.targets)
            let metadata = Contract.metadata(for: commitment)
            guard metadata.sourceID == source.id,
                  metadata.eventSystem.utf8.elementsEqual(system.utf8)
                    || metadata.eventSystem.utf8.elementsEqual(source.systems.recordRetraction.rawValue.utf8) else {
                throw JournalError.eventIdentityMismatch
            }
            let recordings = try writeRecordings(payload.recordings, reservations: reservations[payloadIndex], sourceID: source.id)
            if let existing = try existingDelivery(payload: payload, commitment: commitment) {
                try matchRecordings(recordings, to: existing)
                deliveryIDs.append(existing)
                continue
            }
            guard nextSequence < Int64.max else { throw JournalError.sequenceExhausted }
            let id = UUID()
            try insert(id: id, sequence: nextSequence, payload: payload, commitment: commitment)
            try attachRecordings(recordings, to: id)
            nextSequence += 1
            try checkByteLimit()
            deliveryIDs.append(id)
        }
        return deliveryIDs
    }

    /// Exact commitments reuse their pending or delivered row; distinct representations retain separate custody.
    private func existingDelivery(payload: Payload, commitment: Contract.Commitment) throws -> UUID? {
        let metadata = Contract.metadata(for: commitment)
        let rows = try database.query(
            """
            SELECT id, payload, targets, node_count FROM delivery
            WHERE source_id = ? AND event_system = ? AND event_value = ? AND payload_digest = ? AND target_digest = ?
            """,
            [
                .text(metadata.sourceID.lowercase), .text(metadata.eventSystem), .text(metadata.eventValue),
                .text(metadata.payloadSHA256), .text(metadata.targetSHA256)
            ]
        ) { statement in
            guard try DeliverySQLite.blob(statement, 2) == Contract.serializedTargets(for: commitment),
                  sqlite3_column_int64(statement, 3) == Int64(metadata.nodeCount) else { throw JournalError.corruptJournal }
            if sqlite3_column_type(statement, 1) != SQLITE_NULL {
                guard try DeliverySQLite.blob(statement, 1) == payload.bytes else { throw JournalError.eventIdentityMismatch }
            }
            return try Self.identifier(statement, 0)
        }
        guard let id = rows.first else {
            return nil
        }
        _ = try storedReceipt(id)
        return id
    }

    private func insert(
        id: UUID, sequence: Int64, payload: Payload, commitment: Contract.Commitment
    ) throws {
        let metadata = Contract.metadata(for: commitment)
        let sourceID = metadata.sourceID
        let intent = Contract.serializedTargets(for: commitment)
        let count = try database.query("SELECT count(*) FROM delivery") { sqlite3_column_int64($0, 0) }
        guard let count = count.first, count < limits.maximumEvents else { throw JournalError.capacityExceeded }
        try database.execute(
            """
            INSERT INTO delivery(id, source_id, sequence, event_system, event_value,
                payload, targets, payload_digest, target_digest, node_count, selected_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(id.lowercase), .text(sourceID.lowercase), .integer(sequence), .text(metadata.eventSystem), .text(metadata.eventValue),
                .blob(payload.bytes), .blob(intent),
                .text(metadata.payloadSHA256), .text(metadata.targetSHA256), .integer(Int64(metadata.nodeCount)),
                payload.selectedAt.map { .real($0.timeIntervalSince1970) } ?? .null
            ]
        )
        try database.execute("UPDATE source_state SET next_sequence = ? WHERE source_id = ?", [.integer(sequence + 1), .text(sourceID.lowercase)])
    }

    func checkByteLimit() throws {
        try DeliveryJournalSchema.checkByteLimit(database, maximumBytes: limits.maximumBytes)
    }

    private func storedReceipt(_ id: UUID) throws -> Contract.Receipt? {
        let rows = try database.query(
            """
            SELECT d.receipt, d.source_id, d.event_system, d.event_value, d.payload_digest, d.target_digest, d.node_count
            FROM delivery d JOIN source_state s ON s.source_id = d.source_id WHERE d.id = ?
            """, [.text(id.lowercase)]
        ) { statement in
            if sqlite3_column_type(statement, 0) == SQLITE_NULL {
                return Optional<Contract.Receipt>.none
            }
            let receipt = try JSONDecoder().decode(Contract.Receipt.self, from: DeliverySQLite.blob(statement, 0))
            let sourceID = try Self.identifier(statement, 1)
            let system = try DeliverySQLite.text(statement, 2)
            let metadata = DeliveryCommitment(
                sourceID: sourceID,
                eventSystem: system,
                eventValue: try DeliverySQLite.text(statement, 3),
                payloadSHA256: try DeliverySQLite.text(statement, 4),
                targetSHA256: try DeliverySQLite.text(statement, 5),
                nodeCount: Int(sqlite3_column_int64(statement, 6))
            )
            do {
                try Contract.verify(receipt, against: metadata)
            } catch {
                throw JournalError.corruptJournal
            }
            return receipt
        }
        guard let row = rows.first else { throw JournalError.unknownDelivery }
        return row
    }

    func loadAttempt(_ id: UUID) throws -> Attempt {
        let recordings = try recordingReferences(for: id)
        let rows = try database.query(
            """
            SELECT d.source_id, d.payload, d.targets, d.payload_digest, d.target_digest,
                d.node_count, d.attempt_count, d.event_value, d.event_system
            FROM delivery d JOIN source_state s ON s.source_id = d.source_id WHERE d.id = ?
            """,
            [.text(id.lowercase)]
        ) { statement in
            guard (1...DeliveryJournalSchema.maximumPayloadBytes).contains(Int(sqlite3_column_bytes(statement, 1))) else {
                throw JournalError.corruptJournal
            }
            let bytes = try DeliverySQLite.blob(statement, 1)
            let targets = try JSONDecoder().decode([Contract.Target].self, from: DeliverySQLite.blob(statement, 2))
            let sourceID = try Self.identifier(statement, 0)
            let commitment = try Contract.commitment(sourceID: sourceID, originalBytes: bytes, targets: targets)
            let system = try DeliverySQLite.text(statement, 8)
            let expected = DeliveryCommitment(
                sourceID: sourceID,
                eventSystem: system,
                eventValue: try DeliverySQLite.text(statement, 7),
                payloadSHA256: try DeliverySQLite.text(statement, 3),
                targetSHA256: try DeliverySQLite.text(statement, 4),
                nodeCount: Int(sqlite3_column_int64(statement, 5))
            )
            guard Contract.metadata(for: commitment) == expected else { throw JournalError.corruptJournal }
            let previousAttempts = Int(sqlite3_column_int64(statement, 6))
            return Attempt(
                deliveryID: id,
                bytes: bytes,
                commitment: commitment,
                custodyWasUncertain: previousAttempts > 0,
                attemptCount: min(previousAttempts + 1, 1_000_000),
                recordings: recordings
            )
        }
        guard let row = rows.first else { throw JournalError.unknownDelivery }
        return row
    }
}


extension DeliveryJournal {
    static func identifier(_ statement: OpaquePointer, _ column: Int32) throws -> UUID {
        guard let value = UUID(uuidString: try DeliverySQLite.text(statement, column)) else { throw JournalError.corruptJournal }
        return value
    }
}


extension UUID {
    fileprivate var lowercase: String { uuidString.lowercased() }
}
