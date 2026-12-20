// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor
import VaporTesting


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryWithdrawalTests {
    private typealias Clinical = ClinicalEventStoreTests

    private static func prepare(on app: Application) async throws -> Clinical.Fixture {
        let data = try await Clinical.prepare(on: app)
        try await AuthContext.$current.withValue(Clinical.participant) {
            _ = try await ClinicalEventStore(database: app.db).accept(
                Clinical.event(source: data.source), sourceID: data.source.id, targets: data.targets, installation: data.installation
            )
        }
        let sql = try #require(app.db as? any SQLDatabase)
        let consent = try #require(try await EnrollmentConsent.find(data.consentIDs[0], on: app.db))
        try await sql.raw("""
            INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, assigned_version, assigned_at, projection)
            VALUES ('withdrawal', \(bind: data.enrollmentIDs[0]), \(bind: consent.presentationProof.presentationID),
                CURRENT_TIMESTAMP, 1, CURRENT_TIMESTAMP, '{}')
            """)
            .run()
        return data
    }

    private static func verify(_ data: Clinical.Fixture, on app: Application) async throws {
        let store = ClinicalEventStore(database: app.db)
        try await Clinical.expectRows(events: 1, nodes: 2, facts: 1, grants: 2, on: app.db)
        #expect(try await store.effectiveGrantCount(studyID: data.studyIDs[0]) == 0)
        #expect(try await store.effectiveGrantCount(studyID: data.studyIDs[1]) == 1)
        #expect(try await EnrollmentConsent.find(data.consentIDs[0], on: app.db) != nil)
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await sql.raw("""
            SELECT e.id FROM enrollments e JOIN task_occurrences t ON t.enrollment_id = e.id
            WHERE e.id = \(bind: data.enrollmentIDs[0]) AND t.invalidated_at = e.withdrawn_at AND e.task_closure_base = 1
            """)
            .all().count == 1)
    }

    private static func checkFrozen(_ request: RecoveryWithdrawal, on app: Application) async throws {
        var selection = ExportScope.full
        selection.subjectIds = [request.enrollmentID.uuidString.lowercased()]
        let scope = try ExportScope(selection)
        let header = ExportMembership.Header(
            studyID: request.studyID,
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: Date(),
            versions: .current,
            scope: scope.value,
            subjectOwners: [.init(enrollmentID: request.enrollmentID, participantID: request.participantID)]
        )
        await #expect(throws: RecoveryGateError.pending) {
            try await app.db.transaction { transaction in
                try await StudyDataQuery(database: transaction).lockFrozenOwners(header, scope: scope)
            }
        }
    }

    private static func checkPending(
        _ request: RecoveryWithdrawal, data: Clinical.Fixture, gates: RecoveryGateRepository, on app: Application
    ) async throws {
        let study = request.studyID
        let id = request.enrollmentID
        await #expect(throws: RecoveryGateError.pending) {
            try await gates.effect(RecoveryGateScopes(write: [.study(team: request.teamID, study: study)])) { _ in }
        }
        await #expect(throws: RecoveryGateError.pending) {
            try await app.db.transaction { transaction in
                let query = StudyDataQuery(database: transaction)
                return try await query.fence(query.page(studyID: study), studyID: study)
            }
        }
        await #expect(throws: RecoveryGateError.pending) {
            try await app.grove[ConsentService.self].taskPage(enrollmentID: id, cursor: nil, limit: 1)
        }
        await #expect(throws: RecoveryGateError.pending) {
            try await app.grove[ConsentService.self].collectionPlan(enrollmentID: id)
        }
        await #expect(throws: RecoveryGateError.pending) {
            try await ClinicalEventStore(database: app.db).accept(
                Clinical.event(source: data.source, sequence: 2), sourceID: data.source.id, targets: data.targets, installation: data.installation
            )
        }
        try await checkFrozen(request, on: app)
        let sibling = try await app.db.transaction { transaction in
            let query = StudyDataQuery(database: transaction)
            return try await query.fence(query.page(studyID: data.studyIDs[1]), studyID: data.studyIDs[1])
        }
        #expect(sibling.grants.count == 1)
        let other = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "sibling")
        let peer = Enrollment(participantId: try other.requireID(), studyId: study, currentRevision: 1)
        try await peer.save(on: app.db)
        let key = RecoveryScopeID.enrollment(
            team: request.teamID, study: study, participant: try other.requireID(), enrollment: try peer.requireID()
        )
        try await gates.effect(RecoveryGateScopes(read: [key])) { transaction in
            _ = try await ConsentRepository(database: transaction).lockEnrollment(id: peer.requireID(), on: transaction)
        }
    }

    private static func verifyAudit(id: UUID, effect: RecoveryWithdrawalEffect, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await sql.raw("""
            SELECT id FROM audit_events WHERE action = \(bind: AuditEvent.Action.enrollmentWithdrawn.rawValue)
                AND target_id = \(bind: id)
            """)
            .all()
            .map { try $0.decode(column: "id", as: UUID.self) } == [effect.auditID])
    }

    private static func verifyFailedSeal(
        _ pending: RecoveryGateRecord, id: UUID, effect: RecoveryWithdrawalEffect, gates: RecoveryGateRepository, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("UPDATE enrollments SET state_version = state_version + 1 WHERE id = \(bind: id)").run()
        await #expect(throws: RecoveryGateError.mismatch) {
            try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: id)
        }
        #expect(try await gates.pendingWithdrawal(id)?.operation.id == pending.operation.id)
        #expect(try await !gates.record(pending.operation.id).sealed)
        try await sql.raw("UPDATE enrollments SET state_version = \(bind: effect.resultingVersion) WHERE id = \(bind: id)").run()
    }

    @Test
    func pendingWithdrawalBlocksOnlyItsOwnersAndSealsOnce() async throws {
        let fixture = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let principal = UUID()
        try await TestApp.withApp(membershipRecovery: { app in
            try .active(RecoveryMembershipRuntime(
                gates: fixture.repository(for: app),
                store: store,
                epochStarts: [.init(epoch: 1, firstSequence: 1)],
                principal: { actor, _ in
                    guard actor == Clinical.participant.auditContext.actor else { throw RecoveryGateError.mismatch }
                    return principal
                }
            ))
        }) { app, _ in
            let data = try await Self.prepare(on: app)
            let gates = try fixture.repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            let id = data.enrollmentIDs[0]
            let service = app.grove[ParticipantEnrollmentService.self]
            try await AuthContext.$current.withValue(Clinical.participant) {
                await store.refuse("reservations")
                await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await service.withdraw(enrollmentId: id) }
                let pending = try #require(try await gates.pendingWithdrawal(id))
                guard case .withdrawal(let request) = pending.operation.request else { throw RecoveryGateError.invalid }
                #expect(request.principalID == principal && request.enrollmentID == id && request.studyID == data.studyIDs[0])
                #expect(request.adoptions.map(\.consentID) == [data.consentIDs[0]])
                #expect(try await Enrollment.find(id, on: app.db)?.withdrawnAt == nil)
                try await Self.checkPending(request, data: data, gates: gates, on: app)
                await store.refuse("results")
                await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await service.withdraw(enrollmentId: id) }
                let decided = try await gates.record(pending.operation.id)
                guard case .withdrawn(let effect) = decided.outbox?.outcome else { throw RecoveryGateError.invalid }
                #expect(!decided.sealed && effect.resultingVersion == request.predecessorVersion + 1)
                await store.refuse(nil)
                try await Self.verifyFailedSeal(pending, id: id, effect: effect, gates: gates, on: app)
                let response = try await service.withdraw(enrollmentId: id)
                #expect(response.stateVersion == effect.resultingVersion && response.withdrawnAt != nil)
                #expect(try await gates.record(pending.operation.id).sealed)
                #expect(try await gates.pendingWithdrawal(id) == nil)
                #expect(try await RecoveryWithdrawal.effectiveTime(id, on: app.db) == effect.effectiveAtMicroseconds)
                try await Self.verifyAudit(id: id, effect: effect, on: app)
                try await Self.verify(data, on: app)
            }
        }
    }
}


extension RecoveryWithdrawalTests {
    private static func history(
        id: UUID, principal: UUID, older: Bool, gates: RecoveryGateRepository, on app: Application
    ) async throws -> (RecoveryJournalReservation, RecoveryJournalResult) {
        let writer = gates.writer
        let enrollment = try #require(try await Enrollment.find(id, on: app.db))
        let now = Date()
        let current = try await gates.transaction { transaction, _ in
            try await RecoveryWithdrawal.capture(enrollment, principalID: principal, at: now, on: transaction)
        }
        let time = try GroupService.microseconds(now)
        let later = RecoveryWithdrawal.Adoption(consentID: UUID(), publicationID: UUID(), revision: 2, acceptedAt: time)
        let request = RecoveryWithdrawal(
            teamID: current.teamID,
            studyID: current.studyID,
            participantID: current.participantID,
            principalID: principal,
            enrollmentID: id,
            createdAtMicroseconds: current.createdAtMicroseconds,
            predecessorVersion: older ? 3 : 2,
            revision: older ? 2 : 1,
            adoptions: older ? current.adoptions + [later] : current.adoptions
        )
        let reservation = try RecoveryJournalReservation(
            binding: writer, sequence: 2, operationID: UUID(), scopes: request.scopes, operation: .withdrawal(request)
        )
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalReservation(
                binding: writer,
                sequence: 2,
                operationID: UUID(),
                scopes: .init(read: [], write: request.scopes.write),
                operation: .withdrawal(request)
            )
        }
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalResult(reservation: reservation, outcome: .withdrawn(.init(
                resultingVersion: request.predecessorVersion, effectiveAtMicroseconds: time, auditID: UUID(), taskClosureBase: 1
            )))
        }
        let effect = RecoveryWithdrawalEffect(
            resultingVersion: request.predecessorVersion + 1, effectiveAtMicroseconds: time, auditID: UUID(), taskClosureBase: 1
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .withdrawn(effect))
        return (reservation, result)
    }

    private static func appendAfterMembership(
        _ reservation: RecoveryJournalReservation, result: RecoveryJournalResult, replay: RecoveryMembershipReplay, store: JournalTestStore
    ) async throws -> [Data] {
        let writer = reservation.binding
        guard case .withdrawal(let request) = reservation.operation else { throw RecoveryGateError.invalid }
        let membership = try RecoveryGateTests.Fixture().operation(team: request.teamID).reservation(binding: writer, sequence: 1)
        let rejected = try RecoveryJournalResult(reservation: membership, outcome: .rejected)
        try await store.inject(key: writer.prefix + "reservations/1", record: membership)
        try await store.inject(key: writer.prefix + "results/1", record: rejected)
        let prefix = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(rejected))
        try await replay.replay(sealedCut: 0, resultDigests: [prefix])
        try await store.inject(key: writer.prefix + "reservations/2", record: reservation)
        try await store.inject(key: writer.prefix + "results/2", record: result)
        return [prefix, try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))]
    }

    private static func verifyRollback(
        _ replay: RecoveryMembershipReplay, digests: [Data], id: UUID, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("""
            CREATE TRIGGER reject_closure BEFORE INSERT ON audit_events FOR EACH ROW
            WHEN (NEW.action = 'tasks.invalidated') EXECUTE FUNCTION trove_reject_audit_mutation()
            """)
            .run()
        await #expect(throws: (any Error).self) { try await replay.replay(sealedCut: 1, resultDigests: digests) }
        #expect(try await Enrollment.find(id, on: database)?.withdrawnAt == nil)
        #expect(try await sql.raw("SELECT operation_id FROM recovery_operations WHERE candidate = 2").all().isEmpty)
        try await sql.raw("DROP TRIGGER reject_closure ON audit_events").run()
    }

    @Test(arguments: [false, true])
    func replayChecksOwnershipAndAuditBeforeReceipting(older: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let data = try await Self.prepare(on: app)
            let gate = RecoveryGateTests.Fixture()
            let gates = try gate.repository(for: app)
            try await gates.transition(.bootstrap)
            let principal = UUID()
            let id = data.enrollmentIDs[0]
            let (reservation, result) = try await Self.history(id: id, principal: principal, older: older, gates: gates, on: app)
            guard case .withdrawn(let effect) = result.outcome else { throw RecoveryGateError.invalid }
            let store = JournalTestStore()
            let epochs = [RecoveryJournal.EpochStart(epoch: 1, firstSequence: 1)]
            let replay = RecoveryMembershipReplay(gates: gates, store: store, epochStarts: epochs, principal: { _, _ in principal })
            let digests = try await Self.appendAfterMembership(reservation, result: result, replay: replay, store: store)
            let wrong = RecoveryMembershipReplay(gates: gates, store: store, epochStarts: epochs, principal: { _, _ in UUID() })
            await #expect(throws: RecoveryGateError.mismatch) { try await wrong.replay(sealedCut: 1, resultDigests: digests) }
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.verifyRollback(replay, digests: digests, id: id, on: app.db)
            for _ in 0..<2 {
                try await replay.replay(sealedCut: 1, resultDigests: digests)
                try await Self.verify(data, on: app)
            }
            let restored = try #require(try await Enrollment.find(id, on: app.db))
            #expect(restored.stateVersion == effect.resultingVersion && restored.currentRevision == 1)
            #expect(try await EnrollmentConsent.query(on: app.db).filter(\.$enrollment.$id == id).count() == 1)
            #expect(try await RecoveryWithdrawal.effectiveTime(id, on: app.db) == effect.effectiveAtMicroseconds)
            #expect(try await sql.raw("""
                SELECT id FROM audit_events WHERE correlation_id = \(bind: effect.auditID)
                    AND action = \(bind: AuditEvent.Action.enrollmentWithdrawn.rawValue) AND target_id = \(bind: id)
                """)
                .all().count == 1)
            try await sql.raw("UPDATE enrollments SET state_version = state_version + 1 WHERE id = \(bind: id)").run()
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: digests) }
        }
    }
}
