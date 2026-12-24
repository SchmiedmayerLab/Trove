//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// Resubmissions of one retained version: additional exact custody bytes and studies that receive it later, never
/// additional facts.
/// Called inside the acceptance transaction with the participant/source owner already locked.
struct ClinicalEventRepresentationStore {
    private static var conflict: ServerError {
        .conflict("Record version conflicts with retained clinical content")
    }

    let database: any Database
    let source: SourceBinding
    let auditContext: AuditEvent.Context
    let providerRegistrationID: UUID?

    init(database: any Database, source: SourceBinding, context: AuthContext) {
        self.init(database: database, source: source, auditContext: context.auditContext)
    }

    init(database: any Database, source: SourceBinding, auditContext: AuditEvent.Context, providerRegistrationID: UUID? = nil) {
        self.database = database
        self.source = source
        self.auditContext = auditContext
        self.providerRegistrationID = providerRegistrationID
    }

    /// Receipt recovery deliberately omits clinical bytes and does not re-evaluate authority.
    static func receipt(eventID: UUID, digest: String, intent: String, on sql: any SQLDatabase) async throws -> ClinicalEventReceipt? {
        guard let row = try await sql.raw("""
            SELECT e.id, e.source_id, e.identifier_system, e.identifier_value, \(bind: intent) AS target_intent,
                r.raw_sha256, r.received_at, r.node_count
            FROM (
                SELECT id AS event_id, raw_sha256, received_at, node_count FROM clinical_events WHERE id = \(bind: eventID)
                UNION ALL
                SELECT event_id, raw_sha256, received_at, node_count FROM clinical_event_representations WHERE event_id = \(bind: eventID)
            ) r JOIN clinical_events e ON e.id = r.event_id
            WHERE r.raw_sha256 = \(bind: digest)
            """)
            .first() else { return nil }
        return try ClinicalEventReceipt(row: row)
    }

    /// Whether the retained event was accepted for exactly these targets, at first or by a later submission.
    static func accepted(_ intent: String, eventID: UUID, on sql: any SQLDatabase) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT id FROM clinical_events WHERE id = \(bind: eventID) AND target_intent = \(bind: intent)
            UNION ALL
            SELECT event_id AS id FROM clinical_attribution_commands WHERE event_id = \(bind: eventID) AND target_intent = \(bind: intent)
            """)
            .first()
        return row != nil
    }

    /// Returns the receipt of a retained event. New bytes and new targets each need the authority of a first admission,
    /// which is checked once for both.
    func replay(_ event: ValidatedExchangeEvent, intent: ClinicalEventIntent, digest: String) async throws -> ClinicalEventReceipt? {
        guard let sql = database as? any SQLDatabase else { throw ServerError.unexpectedError }
        guard let original = try await sql.raw("""
            SELECT id, source_id, raw_sha256, raw_bytes FROM clinical_events WHERE identifier_system = \(bind: event.eventIdentifierSystem)
                AND identifier_value = \(bind: event.eventIdentifierValue)
            """)
            .first() else { return nil }
        guard try original.decode(column: "source_id", as: UUID.self) == source.id else {
            throw ServerError.conflict("Event identity already exists with a different source")
        }
        let eventID = try original.decode(column: "id", as: UUID.self)
        let retainsBytes = try await retains(event.rawBytes, digest: digest, original: original, eventID: eventID, on: sql)
        let acceptedTargets = try await Self.accepted(intent.serialized, eventID: eventID, on: sql)
        if !retainsBytes || !acceptedTargets {
            if !acceptedTargets {
                try await requireCurrent(eventID, on: sql)
            }
            let grants = ClinicalGrantStore(
                database: database,
                source: source,
                auditContext: auditContext,
                acceptedAt: Date(),
                providerRegistrationID: providerRegistrationID
            )
            let authorities = try await grants.authorities(outputs: event.collectionOutputs, intent: intent, requireCustodyCoverage: true)
            if !retainsBytes {
                try await insert(event, eventID: eventID, digest: digest, receivedAt: grants.acceptedAt, on: sql)
            }
            if !acceptedTargets {
                try await ClinicalAttributionStore(database: database)
                    .grant(authorities, commandID: UUID(), eventID: eventID, intent: intent, grants: grants)
            }
        }
        guard let receipt = try await Self.receipt(eventID: eventID, digest: digest, intent: intent.serialized, on: sql) else {
            throw ServerError.unexpectedError
        }
        return receipt
    }
}


extension ClinicalEventRepresentationStore {
    /// Whether exactly these bytes are retained. Other bytes must be a representation of the same clinical content.
    private func retains(
        _ bytes: Data, digest: String, original: any SQLRow, eventID: UUID, on sql: any SQLDatabase
    ) async throws -> Bool {
        let originalBytes = try original.decode(column: "raw_bytes", as: Data.self)
        if try original.decode(column: "raw_sha256", as: String.self) == digest {
            guard originalBytes == bytes else { throw Self.conflict }
            return true
        }
        if let retained = try await sql.raw("""
            SELECT raw_bytes FROM clinical_event_representations
            WHERE event_id = \(bind: eventID) AND raw_sha256 = \(bind: digest)
            """)
            .first() {
            guard try retained.decode(column: "raw_bytes", as: Data.self) == bytes else { throw Self.conflict }
            return true
        }
        try await verify(bytes, original: originalBytes, eventID: eventID, on: sql)
        return false
    }

    /// A deleted or replaced record version reaches no further study, so its submission for one ends here.
    private func requireCurrent(_ eventID: UUID, on sql: any SQLDatabase) async throws {
        let current = try await sql.raw("""
            SELECT r.event_id FROM clinical_record_events r WHERE r.event_id = \(bind: eventID)
                AND \(ClinicalRecordStore.currentPredicate(on: sql))
                AND NOT \(ClinicalRecordStore.retracted("r.record_id"))
            """)
            .first()
        guard current != nil else { throw CollectionClosedRefusal.recordReplaced }
    }

    private func verify(_ bytes: Data, original: Data, eventID: UUID, on sql: any SQLDatabase) async throws {
        guard (try? ClinicalRecordEquivalence.accepts(bytes, asRepresentationOf: original)) == true else { throw Self.conflict }
        // A snapshot first seen in an additional representation is equally immutable.
        // Walk the composite key one bounded record at a time, without loading its whole history.
        var previousDigest = ""
        while let row = try await sql.raw("""
            SELECT raw_sha256, raw_bytes FROM clinical_event_representations
            WHERE event_id = \(bind: eventID) AND raw_sha256 > \(bind: previousDigest)
            ORDER BY raw_sha256 LIMIT 1
            """)
            .first() {
            let retained = try row.decode(column: "raw_bytes", as: Data.self)
            guard (try? ClinicalRecordEquivalence.accepts(bytes, asRepresentationOf: retained)) == true else { throw Self.conflict }
            previousDigest = try row.decode(column: "raw_sha256", as: String.self)
        }
    }

    /// A new representation is new custody, even though its clinical version is retained.
    /// Producer enrollment snapshots confer no authority and cannot refresh existing grants.
    private func insert(
        _ event: ValidatedExchangeEvent, eventID: UUID, digest: String, receivedAt: Date, on sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            INSERT INTO clinical_event_representations (event_id, raw_sha256, raw_bytes, validator_identity, received_at, node_count)
            VALUES (\(bind: eventID), \(bind: digest), \(bind: event.rawBytes), \(bind: event.validatorIdentity),
                \(bind: receivedAt), \(bind: event.nodes.count))
            """)
            .run()
        try await AuditRepository.recordMutation(.init(
            context: auditContext,
            action: .clinicalEventAccepted,
            scope: .participantSource(participantID: source.participantID, sourceBindingID: source.id),
            target: .init(id: eventID)
        ), on: database)
    }
}
