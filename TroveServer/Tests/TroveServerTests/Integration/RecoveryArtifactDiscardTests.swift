// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryArtifactDiscardTests {
    private static func reference(study: UUID, team: UUID) -> ArtifactReference {
        .init(
            id: UUID(),
            ownerID: study,
            purpose: .publication,
            digest: String(repeating: "0", count: 64),
            byteCount: 1,
            scope: .study(.init(studyID: study, groupID: team))
        )
    }

    private static func history(
        _ reference: ArtifactReference, gates: RecoveryGateRepository, on database: any Database
    ) async throws -> (RecoveryMembershipReplay, [Data]) {
        let request = try await RecoveryArtifactDiscard.capture(reference, declarationID: nil, on: database)
        let reservation = try RecoveryJournalReservation(
            binding: gates.writer, sequence: 1, operationID: UUID(), scopes: request.scopes, operation: .artifactDiscard(request)
        )
        let effect = RecoveryArtifactDiscardEffect(
            predecessor: .ready, effectiveAtMicroseconds: try GroupService.microseconds(Date()), auditID: UUID()
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .artifactDiscarded(effect))
        let store = JournalTestStore()
        try await store.inject(key: gates.writer.prefix + "reservations/1", record: reservation)
        try await store.inject(key: gates.writer.prefix + "results/1", record: result)
        let replay = RecoveryMembershipReplay(gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
            throw RecoveryGateError.invalid
        }
        return (replay, [try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))])
    }

    private static func tombstoneCount(_ reference: ArtifactReference, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        return try await sql.raw("SELECT operation_id FROM public.recovery_operations WHERE retired_artifact_id = \(bind: reference.id)").all().count
    }

    @Test
    func cleanupWaitsForSealingAndReusesOriginalTombstone() async throws {
        let provider = InMemoryObjectStorageProvider()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let journalStore = RecoveryMembershipServiceTests.Store()
            let runtime = try RecoveryMembershipRuntime(gates: gates, store: journalStore, epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
                throw RecoveryGateError.invalid
            }
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let retired = try await store.stage(
                Data([1]),
                purpose: .publication,
                ownerID: fixture.first,
                scope: .init(studyID: fixture.first, groupID: fixture.team),
                now: now.addingTimeInterval(-7200)
            )
            let other = try await store.stage(
                Data([1]), purpose: .publication, ownerID: fixture.second, scope: .init(studyID: fixture.second, groupID: fixture.team), now: now
            )
            await journalStore.refuse("results")
            #expect(try await store.cleanup(now: now, recovery: .active(runtime)).failed == 1)
            #expect(try await provider.keys(prefix: retired.key) == [retired.key])
            #expect(try await StoredArtifact.find(retired.id, on: app.db)?.state == .discarding)
            #expect(try await Self.tombstoneCount(retired, on: app.db) == 1)
            await journalStore.refuse(nil)
            #expect(try await store.cleanup(now: now, recovery: .active(runtime)).deleted == 1)
            let lastSweep = now.addingTimeInterval(ArtifactStore.finalCleanupDelay)
            // Keep the other artifact independently alive without changing its bytes or identity.
            try await app.db.transaction { transaction in try await store.retain(other, on: transaction, now: now) }
            #expect(try await store.cleanup(now: lastSweep, recovery: .active(runtime)).deleted == 1)
            #expect(try await Self.tombstoneCount(retired, on: app.db) == 1)
            #expect(await journalStore.keys(prefix: fixture.writer.prefix).count == 2)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM public.audit_events WHERE target_id = \(bind: retired.id)").all().count == 1)
            #expect(try await StoredArtifact.find(retired.id, on: app.db)?.cleanupAfter == nil)
            #expect(try await provider.keys(prefix: other.key) == [other.key])
        }
    }

    @Test(arguments: [false, true])
    func replaySuppressesAnEarlierOrAbsentArtifactAndIsRepeatable(absent: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let retired = Self.reference(study: fixture.first, team: fixture.team)
            let unrelated = Self.reference(study: fixture.second, team: fixture.team)
            if !absent { try await StoredArtifact(reference: retired, expiresAt: Date()).save(on: app.db) }
            try await StoredArtifact(reference: unrelated, expiresAt: Date()).save(on: app.db)
            let (replay, digests) = try await Self.history(retired, gates: gates, on: app.db)
            try await gates.transition(.fence)
            try await replay.replay(sealedCut: 0, resultDigests: digests)
            try await replay.replay(sealedCut: 0, resultDigests: digests)
            try await replay.replay(sealedCut: 1, resultDigests: digests)
            #expect(try await Self.tombstoneCount(retired, on: app.db) == 1)
            #expect(try await StoredArtifact.find(unrelated.id, on: app.db)?.state == .staging)
            if absent {
                #expect(try await StoredArtifact.find(retired.id, on: app.db) == nil)
                await #expect(throws: (any Error).self) {
                    try await StoredArtifact(reference: retired, expiresAt: Date()).save(on: app.db)
                }
            } else {
                #expect(try await StoredArtifact.find(retired.id, on: app.db)?.state == .discarding)
                await #expect(throws: (any Error).self) {
                    try await StoredArtifact.query(on: app.db).filter(\.$id == retired.id).set(\.$state, to: .ready).update()
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func replayRefusesWrongOwnerEvenIfOnlyTheScopeRemains(absent: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let retired = Self.reference(study: fixture.first, team: fixture.team)
            let other = ArtifactReference(
                id: retired.id,
                ownerID: fixture.second,
                purpose: .publication,
                digest: retired.digest,
                byteCount: retired.byteCount,
                scope: .study(.init(studyID: fixture.second, groupID: fixture.team))
            )
            try await StoredArtifact(reference: other, expiresAt: Date()).save(on: app.db)
            let otherKey = RecoveryScopeID.studyArtifact(team: fixture.team, study: fixture.second, artifact: other.id)
            try await gates.effect(RecoveryGateScopes(read: [otherKey])) { _ in }
            if absent { try await StoredArtifact.query(on: app.db).filter(\.$id == other.id).delete() }
            let (replay, digests) = try await Self.history(retired, gates: gates, on: app.db)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: digests) }
            #expect(try await Self.tombstoneCount(retired, on: app.db) == 0)
        }
    }

    @Test
    func replayRefusesContradictoryReferenceWithoutReceiptOrMutation() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let retired = Self.reference(study: fixture.first, team: fixture.team)
            try await StoredArtifact(reference: retired, expiresAt: Date()).save(on: app.db)
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: fixture.first, artifact: retired)
            let (replay, digests) = try await Self.history(retired, gates: gates, on: app.db)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: digests) }
            #expect(try await Self.tombstoneCount(retired, on: app.db) == 0)
            #expect(try await StoredArtifact.find(retired.id, on: app.db)?.state == .staging)
        }
    }
}
