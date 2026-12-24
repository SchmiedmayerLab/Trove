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
    struct Dispatch: Sendable {
        let authority: ProviderWorkerAuthority
        let request: ProviderAcquisitionRequest
        let pageSequence: Int64
        let staged: Bool

        /// The provider time that this pass covers: the smaller of the first page's time and the cutoff.
        func resumeFrom(after page: ProviderAcquisitionPage) throws -> Int64? {
            guard case .changes = request.query else {
                return nil
            }
            guard let resumeFrom = page.resumeFrom else { throw ProviderFailure.invalidPayload }
            return resumeFrom
        }
    }

    let database: any Database
    let validator: FHIRValidationClient
    let credentialService: ProviderCredentialService
    let keyring: SourceIdentityKeyring
    let worker: ProviderWorkerIdentity
    let facts: ProviderAcquisitionFacts
    let limits: EventSubmissionLimits.Configuration
    let client: any ProviderAcquisitionClient

    private static func omissionID(source: UUID, digest: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((source.uuidString.lowercased() + "/" + digest).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Performs one due checkpoint and keeps a failure with it. Returns false when it turned out to need nothing.
    func perform(_ work: ProviderWorkerStore.Work, now: Date = Date()) async throws -> Bool {
        let checkpointID = try await checkpoint(of: work, now: now)
        var failed: Dispatch?
        do {
            if work.purpose == .changes {
                let retained = ProviderRetainedAttribution(database: database, worker: worker, provider: client.provider)
                if try await retained.run(connectionID: work.connectionID, now: now) > 0 {
                    return true
                }
            }
            guard let dispatch = try await prepare(checkpointID, connectionID: work.connectionID, now: now) else {
                return false
            }
            failed = dispatch
            try await collect(dispatch, now: now)
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let seconds = (error as? ServerError)?.clockWait {
                try await postpone(checkpointID, dispatch: failed, seconds: seconds, now: now)
            } else {
                try await fail(checkpointID, dispatch: failed, failure: .classify(error), now: now)
            }
            throw error
        }
    }

    private func checkpoint(of work: ProviderWorkerStore.Work, now: Date) async throws -> UUID {
        if let id = work.checkpointID {
            return id
        }
        return try await database.transaction { transaction in
            let connection = try await ProviderSQL.connection(work.connectionID, on: transaction)
            try await ProviderSQL.lockParticipant(connection.participantID, on: transaction)
            return try await ProviderCheckpointStore(connectionID: connection.id, sql: ProviderSQL.sql(transaction)).ensureFeed(now: now)
        }
    }

    private func collect(_ dispatch: Dispatch, now: Date) async throws {
        if !dispatch.staged {
            let credentials = try await credentialService.credentials(for: dispatch.authority, now: now)
            do {
                let page = try await client.fetch(dispatch.request, credentials: credentials)
                try Task.checkCancellation()
                try await stage(page, dispatch: dispatch, now: now)
            } catch ProviderFailure.reauthorizationRequired {
                try await credentialService.reject(dispatch.authority)
                throw ProviderFailure.reauthorizationRequired
            } catch ProviderFailure.capacityExceeded {
                guard case .history = dispatch.request.query, try await split(dispatch, now: now) else { throw ProviderFailure.capacityExceeded }
                return
            }
        }
        try await drain(dispatch)
        try await complete(dispatch, now: now)
    }

    /// An answer that is not complete and bounded is not used at all; its range is divided instead.
    private func split(_ dispatch: Dispatch, now: Date) async throws -> Bool {
        try await database.transaction { transaction in
            _ = try await dispatch.authority.lock(on: transaction)
            let store = try ProviderCheckpointStore(connectionID: dispatch.authority.connectionID, sql: ProviderSQL.sql(transaction))
            return try await store.split(store.checkpoint(dispatch.authority.checkpointID), now: now)
        }
    }

    private func stage(_ page: ProviderAcquisitionPage, dispatch: Dispatch, now: Date) async throws {
        guard page.records.count <= ProviderAcquisitionPage.maximumRecords, page.excludedRows >= 0, page.excludedRows <= 100_000,
              page.complete == (page.nextCursor == nil),
              page.nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 && $0 != dispatch.request.cursor }) ?? true else {
            throw ProviderFailure.invalidPayload
        }
        let resumeFrom = try dispatch.resumeFrom(after: page)
        guard page.records.allSatisfy({ !$0.isEmpty && $0.count <= limits.recordBytes }) else { throw ProviderFailure.capacityExceeded }
        let continueUntil = page.complete ? nil : now.addingTimeInterval(ProviderCheckpoint.maximumPageDelay)
        // Complete validation precedes staging. The original page remains unacknowledged on any failure.
        let records = try await unaccepted(page.records, dispatch: dispatch)
        let tokens = Set(dispatch.request.demands.map(\.sourceToken))
        let clock = ContinuousClock()
        var renewAfter = clock.now
        for record in records {
            if clock.now >= renewAfter {
                try await dispatch.authority.renewLease(on: database)
                renewAfter = clock.now + .seconds(60)
            }
            let identity = try await validator.validate(record.bytes)
            let event = try FHIRPointProjection.project(validatedBytes: record.bytes, validatorIdentity: identity)
            guard event.outputs.allSatisfy({ $0.sourceTypeIdentifier.map { tokens.contains($0) } ?? false }) else { throw ProviderFailure.scopeLost }
        }
        try await CollectionOmissionStore.admissionTransaction(on: database) { transaction in
            let authorized = try await dispatch.authority.lock(on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            for (ordinal, record) in records.enumerated() {
                try await sql.raw("""
                    INSERT INTO provider_staged_records (
                        id, checkpoint_id, page_sequence, ordinal, record_bytes, record_digest, target_intent
                    ) VALUES (
                        \(bind: UUID()), \(bind: dispatch.authority.checkpointID), \(bind: dispatch.pageSequence),
                        \(bind: ordinal), \(bind: record.bytes), \(bind: record.digest), 'current-demand'
                    )
                    """)
                    .run()
            }
            try await retain(page.omissions, requestedDemands: dispatch.request.demands, authorized: authorized, on: transaction)
            try await sql.raw("""
                UPDATE provider_checkpoints SET status = 'staged', next_cursor = \(bind: page.nextCursor),
                    page_complete = \(bind: page.complete), excluded_rows = \(bind: page.excludedRows),
                    resume_from = \(bind: resumeFrom), continue_until = \(bind: continueUntil)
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

    /// Passes overlap, so most versions of a page are already in custody. Their exact bytes identify them.
    private func unaccepted(_ records: [Data], dispatch: Dispatch) async throws -> [(bytes: Data, digest: String)] {
        let records = records.map { (bytes: $0, digest: SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()) }
        guard !records.isEmpty else {
            return []
        }
        let accepted = try await ProviderSQL.sql(database)
            .raw("""
                SELECT DISTINCT retained.record_digest FROM provider_staged_records retained
                JOIN provider_checkpoints checkpoint ON checkpoint.id = retained.checkpoint_id
                WHERE checkpoint.connection_id = \(bind: dispatch.authority.connectionID) AND retained.event_id IS NOT NULL
                    AND retained.record_digest IN (\(binds: records.map(\.digest)))
                """)
            .all()
            .map { try $0.decode(column: "record_digest", as: String.self) }
        return records.filter { !accepted.contains($0.digest) }
    }

    /// Each omission targets the current demands whose window contains its row, one entry per demanded profile.
    /// Its identity derives from the source and content, so fetching the same page again retains no second entry.
    private func retain(
        _ omissions: [ProviderOmission],
        requestedDemands: [ProviderDemand],
        authorized: ProviderWorkerAuthority.Authorized,
        on transaction: any Database
    ) async throws {
        guard omissions.count <= ProviderAcquisitionPage.maximumRecords else { throw ProviderFailure.invalidPayload }
        let store = CollectionOmissionStore(
            database: transaction, source: authorized.source, auditContext: authorized.audit, providerConnection: authorized.connection
        )
        for omission in omissions {
            let coversOmission: (ProviderDemand) -> Bool = { $0.sourceToken == omission.sourceToken && $0.covers(omission.effectiveAt) }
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
        let clock = ContinuousClock()
        var renewAfter = clock.now
        var ordinal = -1
        while let row = try await sql.raw("""
            SELECT id, ordinal, record_bytes, record_digest FROM provider_staged_records
            WHERE checkpoint_id = \(bind: dispatch.authority.checkpointID) AND page_sequence = \(bind: dispatch.pageSequence)
                AND event_id IS NULL AND ordinal > \(bind: ordinal) ORDER BY ordinal LIMIT 1
            """)
            .first() {
            try Task.checkCancellation()
            if clock.now >= renewAfter {
                try await dispatch.authority.renewLease(on: database)
                renewAfter = clock.now + .seconds(60)
            }
            ordinal = try row.decode(column: "ordinal", as: Int.self)
            let id = try row.decode(column: "id", as: UUID.self)
            let bytes = try row.decode(column: "record_bytes", as: Data.self)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard try row.decode(column: "record_digest", as: String.self) == digest else { throw ProviderFailure.unavailable }
            let validatorIdentity = try await validator.validate(bytes)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: validatorIdentity)
            try await database.transaction { transaction in
                let authorized = try await dispatch.authority.lock(on: transaction)
                guard try event.collectionOutputs.contains(where: { output in try authorized.demands.contains { try $0.contains(output) } }) else {
                    // The last consent for this record was withdrawn after it was staged.
                    let sql = try ProviderSQL.sql(transaction)
                    try await sql.raw("DELETE FROM provider_staged_records WHERE id = \(bind: id) AND event_id IS NULL").run()
                    try await ProviderCheckpointStore(connectionID: dispatch.authority.connectionID, sql: sql).drop(except: authorized.current)
                    return
                }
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
    }
}
