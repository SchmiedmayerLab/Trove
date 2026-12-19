//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import TroveAPITypes


/// One bounded page per dispatch. Accepted records and the page checkpoint commit independently and recover exactly.
struct ProviderIngestionService: Sendable {
    enum Outcome: Sendable { case accepted, noCurrentDemand, deferred }
    enum Preparation: Sendable { case dispatch(Dispatch), noCurrentDemand, deferred }

    struct Dispatch: Sendable {
        let authority: ProviderWorkerAuthority
        let request: ProviderAcquisitionRequest
        let pageSequence: Int64
        let staged: Bool
    }

    let database: any Database
    let validator: FHIRValidationClient
    let credentialService: ProviderCredentialService
    let keyring: SourceIdentityKeyring
    let worker: ProviderWorkerIdentity
    let facts: ProviderAcquisitionFacts
    let limits: EventSubmissionLimits.Configuration
    let client: any ProviderAcquisitionClient
    var dormantRetention: TimeInterval = 86_400
    var shadowObserver: FHIRValidationShadow?

    private static func omissionID(source: UUID, digest: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((source.uuidString.lowercased() + "/" + digest).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// A configured provider implementation may process only the exact source tokens it qualifies.
    func run(connectionID: UUID, sourceToken: String, now: Date = Date()) async throws -> Bool {
        try await collect(connectionID: connectionID, sourceToken: sourceToken, now: now) == .accepted
    }

    func collect(connectionID: UUID, sourceToken: String, now: Date = Date()) async throws -> Outcome {
        guard client.qualifiedSourceTokens.contains(sourceToken) else { throw ProviderFailure.invalidConfiguration }
        let retained = ProviderRetainedAttribution(database: database, worker: worker, provider: client.provider)
        if try await retained.run(connectionID: connectionID, sourceToken: sourceToken, now: now) > 0 {
            return .accepted
        }
        let dispatch: Dispatch
        switch try await preparation(connectionID: connectionID, sourceToken: sourceToken, now: now) {
        case .dispatch(let prepared): dispatch = prepared
        case .noCurrentDemand: return .noCurrentDemand
        case .deferred: return .deferred
        }
        if !dispatch.staged {
            let credentials = try await credentialService.credentials(for: dispatch.authority, now: now)
            let page = try await client.fetch(dispatch.request, credentials: credentials)
            try Task.checkCancellation()
            try await stage(page, dispatch: dispatch)
        }
        try await drain(dispatch)
        return .accepted
    }

    private func stage(_ page: ProviderAcquisitionPage, dispatch: Dispatch) async throws {
        guard page.records.count <= 256, page.excludedRows >= 0, page.excludedRows <= 100_000,
              page.complete == (page.nextCursor == nil),
              page.nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 && $0 != dispatch.request.cursor }) ?? true else {
            throw ProviderFailure.invalidPayload
        }
        var total = 0
        for bytes in page.records {
            guard !bytes.isEmpty, bytes.count <= limits.recordBytes, bytes.count <= limits.bundleBytes - total else {
                throw ProviderFailure.capacityExceeded
            }
            total += bytes.count
        }
        // Complete validation precedes staging. The original page remains unacknowledged on any failure.
        for bytes in page.records {
            let identity = try await validator.validate(bytes)
            let sample = FHIRValidationShadow.Admission(path: .providerStage, observer: shadowObserver)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: identity, live: sample)
            guard event.outputs.allSatisfy({ $0.sourceTypeIdentifier == dispatch.authority.sourceToken }) else {
                throw ProviderFailure.scopeLost
            }
        }
        try await CollectionOmissionStore.admissionTransaction(on: database) { transaction in
            let authorized = try await dispatch.authority.lock(on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            for (ordinal, bytes) in page.records.enumerated() {
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                try await sql.raw("""
                    INSERT INTO provider_staged_records (
                        id, checkpoint_id, page_sequence, ordinal, record_bytes, record_digest, target_intent
                    ) VALUES (
                        \(bind: UUID()), \(bind: dispatch.authority.checkpointID), \(bind: dispatch.pageSequence),
                        \(bind: ordinal), \(bind: bytes), \(bind: digest), 'current-demand'
                    )
                    """)
                    .run()
            }
            try await retain(page.omissions, requestedDemands: dispatch.request.demands, authorized: authorized, on: transaction)
            try await sql.raw("""
                UPDATE provider_checkpoints SET status = 'staged', next_cursor = \(bind: page.nextCursor),
                    page_complete = \(bind: page.complete), excluded_rows = \(bind: page.excludedRows)
                WHERE id = \(bind: dispatch.authority.checkpointID)
                """)
                .run()
            // An empty page is still an audited fetch outcome; it cannot synthesize clinical data.
            try await AuditRepository.recordMutation(.init(
                context: authorized.audit,
                action: .providerPageStaged,
                scope: .participantProvider(participantID: dispatch.authority.participantID, registrationID: dispatch.authority.registrationID),
                target: .init(id: dispatch.authority.checkpointID, version: String(dispatch.pageSequence))
            ), on: transaction)
        }
    }

    /// Each omission targets the current demands whose window contains its row, one entry per demanded profile.
    /// Its identity derives from the source and content, so fetching the same page again retains no second entry.
    private func retain(
        _ omissions: [ProviderOmission],
        requestedDemands: [ProviderDemand],
        authorized: ProviderWorkerAuthority.Authorized,
        on transaction: any Database
    ) async throws {
        guard omissions.count <= 256 else { throw ProviderFailure.invalidPayload }
        let store = CollectionOmissionStore(
            database: transaction, source: authorized.source, auditContext: authorized.audit, providerConnection: authorized.connection
        )
        for omission in omissions {
            let coversOmission: (ProviderDemand) -> Bool = { ($0.start..<$0.end).contains(omission.effectiveAt) }
            guard requestedDemands.contains(where: coversOmission) else { continue }
            let matching = authorized.demands.filter(coversOmission)
            guard !matching.isEmpty else { throw ProviderFailure.scopeLost }

            for profile in Set(matching.map(\.profile)).sorted() {
                let consents = Array(Set(matching.filter { $0.profile == profile }.map(\.consentID))).sorted { $0.uuidString < $1.uuidString }
                // The identity excludes targets, so each further group of consents adds its targets to the same entry.
                for start in stride(from: 0, to: consents.count, by: 16) {
                    var entry = try CollectionOmissionEntry(
                        omissionID: UUID(),
                        kind: omission.kind,
                        profile: profile,
                        sourceTypeIdentifier: omission.sourceToken,
                        recordSystem: omission.recordSystem,
                        recordValue: omission.recordValue,
                        effectiveStart: omission.effectiveAt,
                        effectiveEnd: nil,
                        reasons: omission.reasons,
                        consentIDs: Array(consents[start..<min(start + 16, consents.count)])
                    )
                    entry = try entry.identified(by: Self.omissionID(source: authorized.source.id, digest: entry.contentSHA256))
                    _ = try await store.retain(entry)
                }
            }
        }
    }

    private func drain(_ dispatch: Dispatch) async throws {
        let sql = try ProviderSQL.sql(database)
        while let row = try await sql.raw("""
            SELECT id, record_bytes, record_digest FROM provider_staged_records
            WHERE checkpoint_id = \(bind: dispatch.authority.checkpointID) AND page_sequence = \(bind: dispatch.pageSequence)
                AND event_id IS NULL ORDER BY ordinal LIMIT 1
            """)
            .first() {
            try Task.checkCancellation()
            let id = try row.decode(column: "id", as: UUID.self)
            let bytes = try row.decode(column: "record_bytes", as: Data.self)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard try row.decode(column: "record_digest", as: String.self) == digest else { throw ProviderFailure.unavailable }
            let validatorIdentity = try await validator.validate(bytes)
            let event = try FHIRPointProjection.project(
                validatedBytes: bytes, validatorIdentity: validatorIdentity, live: .init(path: .providerDrain, observer: shadowObserver)
            )
            try await database.transaction { transaction in
                let receipt = try await ClinicalEventStore(database: transaction).accept(
                    event, commandID: id, worker: dispatch.authority, on: transaction
                )
                try await ProviderSQL.sql(transaction)
                    .raw("""
                        UPDATE provider_staged_records SET event_id = \(bind: receipt.eventID) WHERE id = \(bind: id) AND event_id IS NULL
                        """)
                    .run()
            }
        }
        let exhausted = try await complete(dispatch)
        if exhausted { throw ProviderFailure.capacityExceeded }
    }

    private func complete(_ dispatch: Dispatch) async throws -> Bool {
        try await database.transaction { transaction in
            let authorized = try await dispatch.authority.lock(on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            let row = try await stagedPage(dispatch, on: sql)
            let complete = try row.decode(column: "page_complete", as: Bool.self)
            guard dispatch.pageSequence < Int64.max else { throw ProviderFailure.capacityExceeded }
            let exhausted = !complete && dispatch.pageSequence >= ProviderCheckpoint.maximumPages
            let status = complete ? "complete" : (exhausted ? "blocked" : "ready")
            try await sql.raw("""
                UPDATE provider_checkpoints SET status = \(bind: status),
                    cursor = \(bind: row.decode(column: "next_cursor", as: String?.self)), next_cursor = NULL,
                    accepted_through = \(bind: complete ? dispatch.request.window.upperBound : nil),
                    lease_id = NULL, lease_until = NULL, acquired_at = NULL, acquisition_facts = NULL,
                    page_sequence = page_sequence + 1 WHERE id = \(bind: dispatch.authority.checkpointID)
                """)
                .run()
            try await sql.raw("""
                UPDATE provider_connections SET last_successful_fetch = \(bind: Date()), next_attempt = \(bind: Date().addingTimeInterval(60))
                WHERE id = \(bind: dispatch.authority.connectionID)
                """)
                .run()
            try await AuditRepository.recordMutation(.init(
                context: authorized.audit,
                action: .providerPageAccepted,
                scope: .participantProvider(participantID: dispatch.authority.participantID, registrationID: dispatch.authority.registrationID),
                target: .init(id: dispatch.authority.checkpointID, version: String(dispatch.pageSequence))
            ), on: transaction)
            return exhausted
        }
    }

    /// The staged checkpoint row, once every record of the dispatched page has been accepted.
    private func stagedPage(_ dispatch: Dispatch, on sql: any SQLDatabase) async throws -> any SQLRow {
        let row = try await sql.raw("""
            SELECT page_complete, next_cursor FROM provider_checkpoints WHERE id = \(bind: dispatch.authority.checkpointID) AND status = 'staged'
            """)
            .first()
        let unaccepted = try await sql.raw("""
            SELECT id FROM provider_staged_records WHERE checkpoint_id = \(bind: dispatch.authority.checkpointID)
                AND page_sequence = \(bind: dispatch.pageSequence) AND event_id IS NULL LIMIT 1
            """)
            .all()
        guard let row, unaccepted.isEmpty else {
            throw ProviderFailure.fenced
        }
        return row
    }
}
