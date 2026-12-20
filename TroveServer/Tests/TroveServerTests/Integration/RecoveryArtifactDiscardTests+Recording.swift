// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryArtifactDiscardTests {
    private static func attempts(source: SourceBinding, on database: any Database) async throws -> [RecordingTransferService.Attempt] {
        let rowID = UUID(), expires = Date().addingTimeInterval(3600)
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("""
            INSERT INTO public.recording_transfers (id, source_id, transfer_id, declaration, declaration_sha256, created_at)
            VALUES (\(bind: rowID), \(bind: source.id), \(bind: UUID()), 'fixture', \(bind: String(repeating: "0", count: 64)), CURRENT_TIMESTAMP)
            """)
            .run()
        var attempts: [RecordingTransferService.Attempt] = []
        for number in 1...2 {
            let reference = ArtifactReference(
                id: UUID(),
                ownerID: source.participantID,
                purpose: .recording,
                digest: ArtifactStore.digest(Data([1])),
                byteCount: 1,
                scope: .participantSource(.init(participantID: source.participantID, sourceBindingID: source.id))
            )
            try await StoredArtifact(reference: reference, expiresAt: expires).save(on: database)
            try await sql.raw("""
                INSERT INTO public.recording_transfer_attempts (artifact_id, transfer_row_id, attempt_number, lease_expires_at)
                VALUES (\(bind: reference.id), \(bind: rowID), \(bind: number), \(bind: expires))
                """)
                .run()
            attempts.append(.init(declarationID: rowID, reference: reference))
        }
        let accepted = attempts[1].reference
        try await StoredArtifact.query(on: database).filter(\.$id == accepted.id).set(\.$state, to: .ready).update()
        try await sql.raw("""
            INSERT INTO public.recording_transfer_receipts (artifact_id, stored_byte_count, stored_sha256, verified_at, expires_at)
            VALUES (\(bind: accepted.id), 1, \(bind: accepted.digest), CURRENT_TIMESTAMP, \(bind: expires))
            """)
            .run()
        return attempts
    }

    private static func recordRacingReceipt(_ reference: ArtifactReference, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await StoredArtifact.query(on: database).filter(\.$id == reference.id).set(\.$state, to: .ready).update()
        try await sql.raw("""
            INSERT INTO public.recording_transfer_receipts (artifact_id, stored_byte_count, stored_sha256, verified_at, expires_at)
            SELECT id, byte_count, digest, CURRENT_TIMESTAMP, expires_at FROM public.stored_artifacts WHERE id = \(bind: reference.id)
            """)
            .run()
    }

    private static func assertReconciledAbandon(
        _ settled: RecoveryGateRecord,
        attempt: RecordingTransferService.Attempt,
        receiptArrived: Bool,
        report: ArtifactCleanupReport,
        on database: any Database
    ) async throws {
        if receiptArrived {
            #expect(settled.outbox?.outcome == .rejected)
            #expect(report.deleted == 0)
            #expect(try await StoredArtifact.find(attempt.reference.id, on: database)?.state == .ready)
        } else {
            guard case .artifactDiscarded = try #require(settled.outbox).outcome else {
                Issue.record("Expired abandon did not retain its discard outcome")
                return
            }
            #expect(report.deleted == 1)
            #expect(try await StoredArtifact.find(attempt.reference.id, on: database)?.state == .discarding)
        }
    }

    private static func verifyAbandonClaim(
        _ claim: ArtifactStore.JournaledCleanupClaim, attempt: RecordingTransferService.Attempt, runtime: RecoveryMembershipRuntime
    ) async throws {
        guard case .participantSource(let owner) = attempt.reference.scope else { throw RecoveryGateError.invalid }
        let scope = RecoveryScopeID.sourceArtifact(participant: owner.participantID, source: owner.sourceBindingID, artifact: attempt.reference.id)
        #expect(claim.request.declarationID == attempt.declarationID)
        #expect(claim.request.scope == scope)
        #expect(claim.request.scopes == RecoveryJournalScopes(read: Array(scope.ancestors), write: [scope]))
        let record = try await runtime.gates.record(claim.result.operationID)
        #expect(record.operation.request == .artifactDiscard(claim.request))
        #expect(record.operation.scopes.journal == claim.request.scopes)
        let withoutDeclaration = try await RecoveryArtifactDiscard.capture(attempt.reference, declarationID: nil, on: runtime.gates.database)
        let truncated = ArtifactStore.JournaledCleanupClaim(
            writer: claim.writer,
            request: withoutDeclaration,
            reference: claim.reference,
            result: claim.result,
            lease: claim.lease,
            previousDelete: claim.previousDelete
        )
        let wrong = try RecoveryArtifactCleanupDispatch(id: UUID(), claim: truncated)
        await #expect(throws: RecoveryGateError.mismatch) {
            try await ArtifactStore.beginDispatch(truncated, dispatch: wrong, runtime: runtime)
        }
        #expect(try await ArtifactStore.pendingJournaledDispatches(runtime: runtime).isEmpty)
    }

    @Test
    func abandonRetiresOnlyItsUnreceiptedAttempt() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let journalStore = RecoveryMembershipServiceTests.Store()
            let runtime = try RecoveryMembershipRuntime(gates: gates, store: journalStore, epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
                throw RecoveryGateError.invalid
            }
            try await ParticipantFixtures.createParticipant(on: app.db)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let source = try await SourceBindingFixture.unprovisioned(on: app.db)
                let attempts = try await Self.attempts(source: source, on: app.db)
                let service = RecordingTransferService(
                    database: app.db, storage: app.grove[ObjectStorageService.self], limits: .standard, recovery: .active(runtime)
                )
                await journalStore.refuse("reservations")
                await #expect(throws: (any Error).self) { try await service.abandon(attempts[0]) }
                let interrupted = try #require(try await gates.pendingArtifact(attempts[0].reference.id))
                #expect(interrupted.outbox == nil)
                await journalStore.refuse(nil)
                try await service.abandon(attempts[0])
                try await service.abandon(attempts[0])
                try await service.abandon(attempts[1])
                #expect(try await StoredArtifact.find(attempts[0].reference.id, on: app.db)?.state == .discarding)
                #expect(try await StoredArtifact.find(attempts[1].reference.id, on: app.db)?.state == .ready)
                #expect(await journalStore.keys(prefix: fixture.writer.prefix).count == 2)
                #expect(try await gates.record(interrupted.operation.id).sealed)
                let sql = try #require(app.db as? any SQLDatabase)
                let receipt = try #require(try await sql.raw("SELECT retired_artifact_id FROM public.recovery_operations").first())
                #expect(try receipt.decode(column: "retired_artifact_id", as: UUID.self) == attempts[0].reference.id)
            }
        }
    }

    @Test
    func abandonedRecordingRetainsExactSealedDeclarationAcrossRestart() async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try RecoveryMembershipRuntime(
                gates: gates, store: JournalTestStore(), epochStarts: [.init(epoch: 1, firstSequence: 1)]
            ) { _, _ in throw RecoveryGateError.invalid }
            try await ParticipantFixtures.createParticipant(on: app.db)
            let attempt = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let source = try await SourceBindingFixture.unprovisioned(on: app.db)
                let attempt = try #require(try await Self.attempts(source: source, on: app.db).first)
                let service = RecordingTransferService(
                    database: app.db, storage: app.grove[ObjectStorageService.self], limits: .standard, recovery: .active(runtime)
                )
                try await service.abandon(attempt)
                return attempt
            }
            try await provider.upload(data: Data([1]), key: attempt.reference.key, contentType: attempt.reference.purpose.contentType)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let claim = try #require(try await store.claimJournaled(
                attempt.reference, now: Date().addingTimeInterval(1), auditContext: .artifactCleanup(), runtime: runtime
            ))
            try await Self.verifyAbandonClaim(claim, attempt: attempt, runtime: runtime)
            let dispatch = try RecoveryArtifactCleanupDispatch(id: UUID(), claim: claim)
            try await ArtifactStore.beginDispatch(claim, dispatch: dispatch, runtime: runtime)
            try await TestDatabase.withRestartedApplication(app) { restarted in
                try await Self.verifyRestartedReconciliation(
                    claim: claim, dispatch: dispatch, provider: provider, reopened: fixture.repository(for: restarted)
                )
            }
        }
    }

    @Test(arguments: [false, true])
    func cleanupReconcilesExpiredUndecidedAbandon(receiptArrived: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let journalStore = RecoveryMembershipServiceTests.Store()
            let runtime = try RecoveryMembershipRuntime(gates: gates, store: journalStore, epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
                throw RecoveryGateError.invalid
            }
            try await ParticipantFixtures.createParticipant(on: app.db)
            let attempts = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let source = try await SourceBindingFixture.unprovisioned(on: app.db)
                let attempts = try await Self.attempts(source: source, on: app.db)
                let service = RecordingTransferService(
                    database: app.db, storage: app.grove[ObjectStorageService.self], limits: .standard, recovery: .active(runtime)
                )
                await journalStore.refuse("reservations")
                await #expect(throws: (any Error).self) { try await service.abandon(attempts[0]) }
                return attempts
            }
            let attempt = attempts[0]
            let pending = try #require(try await gates.pendingArtifact(attempt.reference.id))
            #expect(pending.outbox == nil)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            try await app.db.transaction { transaction in try await store.retain(attempts[1].reference, on: transaction) }
            await journalStore.refuse(nil)
            await #expect(throws: RecoveryGateError.pending) {
                try await store.claimJournaled(attempt.reference, now: Date(), auditContext: .artifactCleanup(), runtime: runtime)
            }
            if receiptArrived { try await Self.recordRacingReceipt(attempt.reference, on: app.db) }
            let now = Date().addingTimeInterval(7200)
            let report = try await store.cleanup(now: now, recovery: .active(runtime))
            #expect(report.failed == 0)
            #expect(try await gates.pendingArtifact(attempt.reference.id) == nil)
            let settled = try await gates.record(pending.operation.id)
            #expect(settled.sealed)
            #expect(await journalStore.keys(prefix: fixture.writer.prefix).count == 2)
            try await Self.assertReconciledAbandon(settled, attempt: attempt, receiptArrived: receiptArrived, report: report, on: app.db)
        }
    }
}
