// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryGateTests {
    @Test
    func deletingAStudyCommitsAuditAndOutboxAndSealsAfterDeletion() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.probe(fixture.child)
            try await operation.register(on: gates)
            try await operation.confirmFixture(on: gates)
            let event = AuditEvent(
                context: .init(actor: .init(issuer: "https://identity.example/realm", subject: "synthetic-admin")),
                action: .studyDraftDeleted,
                scope: .study(studyID: fixture.first, groupID: fixture.team),
                target: .init(id: fixture.first)
            )
            let result = Data(event.id.uuidString.utf8)
            try await gates.transaction { transaction, sql in
                _ = try await operation.gate("claim", on: sql, gates: gates)
                try await Self.exerciseClaimedStudyDeletion(fixture: fixture, on: transaction, sql: sql)
                try await AuditRepository.recordMutation(event, on: transaction)
                _ = try await operation.gate("decide_deleted", on: sql, gates: gates, result: result)
            }
            #expect(try await Study.find(fixture.first, on: app.db) == nil)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: event.id)").all().count == 1)
            let row = try #require(try await sql.raw("SELECT outbox FROM recovery_operations WHERE operation_id = \(bind: operation.id)").first())
            #expect(try row.decode(column: "outbox", as: Data.self) == result)
            try await gates.transaction { _, sql in
                _ = try await operation.gate("seal", on: sql, gates: gates, result: result)
            }
            #expect(try await operation.pendingCount(on: gates) == 0)
            try await Self.expectRetiredStudyCannotBeRecreated(fixture.first, team: fixture.team, on: app.db)
            try await gates.effect(RecoveryGateScopes(read: [.team(fixture.team), fixture.sibling])) { _ in }
            await #expect(throws: RecoveryGateError.missingTarget) { try await gates.effect(operation.scopes) { _ in } }
        }
    }

    @Test
    func disappearedStudyCannotExecuteAndOnlyRejectedOutcomeCanSettle() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            let reservation = try await confirmed(operation, on: gates)
            let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
            let restricted = try RecoveryJournalResult(
                reservation: reservation,
                outcome: .restricted(.init(
                    state: .removed,
                    resultingVersion: 2,
                    effectiveAtMicroseconds: 1,
                    auditID: UUID(),
                    invitations: [],
                    grants: []
                ))
            )
            let wrong = try fixture.operation(team: fixture.team, read: [fixture.sibling], id: operation.id)
                .reservation(binding: fixture.writer, sequence: 1)
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await gates.rejectMissing(wrong, result: rejected)
            }
            await #expect(throws: RecoveryGateError.invalid) { try await gates.rejectMissing(reservation, result: rejected) }
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DELETE FROM studies WHERE id = \(bind: fixture.first)").run()
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await gates.decide(reservation) { _ in throw Failure.interrupted }
            }
            await #expect(throws: RecoveryGateError.invalid) { try await gates.rejectMissing(reservation, result: restricted) }
            #expect(try await gates.record(operation.id).outbox == nil)
            try await gates.rejectMissing(reservation, result: rejected)
            try await gates.seal(reservation, verifiedResult: rejected)
            #expect(try await gates.record(operation.id).sealed)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE target_id = \(bind: fixture.first)").all().isEmpty)
            try await gates.effect(RecoveryGateScopes(read: [fixture.sibling])) { _ in }
        }
    }

    private func confirmed(
        _ operation: RecoveryGateOperation, on gates: RecoveryGateRepository
    ) async throws -> RecoveryJournalReservation {
        _ = try await gates.register(operation) { _ in }
        let reservation = try operation.reservation(binding: gates.writer, sequence: 1)
        _ = try await gates.withExclusiveCandidate(reservation) { _ in .confirmed }
        return reservation
    }
}


extension RecoveryGateTests {
    private static func exerciseClaimedStudyDeletion(fixture: Fixture, on transaction: any Database, sql: any SQLDatabase) async throws {
        let repository = StudyRepository(database: transaction)
        await #expect(throws: RecoveryGateError.pending) {
            _ = try await repository.deleteUnusedDraft(id: fixture.first, expectedGroupID: fixture.team, on: transaction)
        }
        let deleted = try #require(try await sql.raw("""
            DELETE FROM studies WHERE id = \(bind: fixture.first) AND group_id = \(bind: fixture.team) RETURNING id
            """)
            .first())
        #expect(try deleted.decode(column: "id", as: UUID.self) == fixture.first)
    }

    private static func expectRetiredStudyCannotBeRecreated(_ study: UUID, team: UUID, on database: any Database) async throws {
        await #expect {
            _ = try await StudyFixtures.createStudy(on: database, groupId: team, id: study, title: "Replacement")
        } throws: { error in
            isRetiredIdentityError(error)
        }
        #expect(try await Study.find(study, on: database) == nil)
        let sql = try #require(database as? any SQLDatabase)
        let identity = try #require(try await sql.raw("""
            SELECT team_id FROM recovery_study_identities WHERE study_id = \(bind: study)
            """)
            .first())
        #expect(try identity.decode(column: "team_id", as: UUID.self) == team)
    }

    private static func isRetiredIdentityError(_ error: any Error) -> Bool {
        let info = (error as? PSQLError)?.serverInfo
        return info?[.sqlState] == "23514" && info?[.message] == "Study identity has already been used"
    }

    private static func retireOnSecondConnection(
        _ study: UUID, team: UUID, admittedOn transaction: any Database, database: any Database
    ) async throws {
        let admitted = try #require(transaction as? any SQLDatabase)
        let admittedIdentity = try #require(try await admitted.raw("SELECT pg_backend_pid() AS pid").first())
        let admittedPID = try admittedIdentity.decode(column: "pid", as: Int32.self)
        try await database.transaction { secondTransaction in
            let second = try #require(secondTransaction as? any SQLDatabase)
            let secondPID = try #require(try await second.raw("SELECT pg_backend_pid() AS pid").first())
            try #require(try admittedPID != secondPID.decode(column: "pid", as: Int32.self))
            try await second.raw("SET LOCAL lock_timeout = '3s'").run()
            try await second.raw("DELETE FROM studies WHERE id = \(bind: study)").run()
        }
        try await expectRetiredStudyCannotBeRecreated(study, team: team, on: database)
    }

    private static func stallSealedRetry(
        _ reservation: RecoveryJournalReservation, on gates: RecoveryGateRepository, app: Application, fixture: Fixture
    ) async throws {
        let arrival = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { arrival.continuation.finish() }
            return try await gates.withExclusiveCandidate(reservation) { _ in
                arrival.continuation.yield(())
                var waiter = release.stream.makeAsyncIterator()
                _ = await waiter.next()
                return .confirmed
            }
        }
        do {
            var reached = arrival.stream.makeAsyncIterator()
            try #require(await reached.next() != nil)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT singleton FROM recovery_environment FOR UPDATE NOWAIT").all().count == 1)
            #expect(try await sql.raw("SELECT scope_id FROM recovery_scopes FOR UPDATE NOWAIT").all().count == 2)
            try await Self.loseAttemptConnection(on: gates, serving: sql)
            #expect(try await gates.record(reservation.operationID).attemptID != nil)
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.withExclusiveCandidate(reservation) { _ in throw Failure.interrupted }
            }
            try await gates.effect(RecoveryGateScopes(read: [fixture.sibling])) { _ in }
            await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.fence) }
            await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.replace(epoch: 2)) }
            release.continuation.finish()
            #expect(try await task.value == .confirmed)
            #expect(try await gates.record(reservation.operationID).attemptID == nil)
        } catch {
            release.continuation.finish()
            _ = await task.result
            throw error
        }
    }

    private static func loseAttemptConnection(on gates: RecoveryGateRepository, serving: any SQLDatabase) async throws {
        let attempt = try #require(gates.attemptPool?.database as? any SQLDatabase)
        let identity = try #require(try await attempt.raw("SELECT pg_backend_pid() AS pid").first())
        let pid = try identity.decode(column: "pid", as: Int32.self)
        // The attempt pool has a single idle connection. Terminate that exact disposable test connection.
        let terminated = try #require(try await serving.raw("""
            SELECT pg_catalog.pg_terminate_backend(pid, 5000) AS stopped FROM pg_catalog.pg_stat_activity
            WHERE pid = \(bind: pid) AND pid <> pg_backend_pid() AND datname = current_database()
                AND pg_catalog.starts_with(datname, 'trove_test_')
            """)
            .first())
        try #require(try terminated.decode(column: "stopped", as: Bool.self))
    }

    private static func raceSharedWriters(
        _ scopes: RecoveryGateScopes, on gates: RecoveryGateRepository, study: UUID
    ) async throws {
        let arrival = AsyncStream<Void>.makeStream()
        let firstRelease = AsyncStream<Void>.makeStream()
        let secondRelease = AsyncStream<Void>.makeStream()
        @Sendable
        func write(waitFor release: AsyncStream<Void>) async throws {
            defer { arrival.continuation.finish() }
            try await gates.effect(scopes) { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL lock_timeout = '3s'").run()
                arrival.continuation.yield(())
                var waiter = release.makeAsyncIterator()
                _ = await waiter.next()
                try await sql.raw("SELECT id FROM studies WHERE id = \(bind: study) FOR UPDATE").run()
                try await sql.raw("UPDATE studies SET draft_revision = \(bind: UUID()) WHERE id = \(bind: study)").run()
            }
        }
        let first = Task { try await write(waitFor: firstRelease.stream) }
        let second = Task { try await write(waitFor: secondRelease.stream) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            arrival.continuation.finish()
        }
        var reached = arrival.stream.makeAsyncIterator()
        let firstArrival: Void? = await reached.next()
        let secondArrival: Void? = await reached.next()
        timeout.cancel()
        firstRelease.continuation.finish()
        secondRelease.continuation.finish()
        let firstResult = await first.result
        let secondResult = await second.result
        try firstResult.get()
        try secondResult.get()
        try #require(firstArrival != nil && secondArrival != nil, "Both writers must reach their domain effect before either takes a domain lock")
    }

    @Test
    func sealedRetryFencesEpochReplacementAndLeavesSingleServingConnectionAvailable() async throws {
        try await TestApp.withApp(postgresConnectionsPerEventLoop: 1) { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            let reservation = try await confirmed(operation, on: gates)
            let result = try await gates.decide(reservation) { _ in .unchanged }
            try await gates.seal(reservation, verifiedResult: result)
            try await Self.stallSealedRetry(reservation, on: gates, app: app, fixture: fixture)
            try await gates.transition(.fence)
            try await gates.transition(.replace(epoch: 2))
            let newWriter = RecoveryJournalBinding(
                environmentID: fixture.writer.environmentID, datasetGeneration: fixture.writer.datasetGeneration, writerEpoch: 2
            )
            let replacement = RecoveryGateRepository(writer: newWriter, database: app.db)
            try await replacement.transition(.activate)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await gates.withExclusiveCandidate(reservation) { _ in throw Failure.interrupted }
            }
            try await replacement.effect(RecoveryGateScopes(read: [fixture.sibling])) { _ in }
        }
    }

    @Test
    func duplicatePendingCandidateDoesNotOccupyAttemptPool() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            let reservation = try await confirmed(operation, on: gates)
            let other = try fixture.operation(team: fixture.other)
            _ = try await gates.register(other) { _ in }
            let unrelated = try other.reservation(binding: fixture.writer, sequence: 2)
            let attempt = try #require(gates.attemptPool?.database as? any SQLDatabase)
            // A blocking regression should fail instead of waiting indefinitely for the decision below.
            try await attempt.raw("SET statement_timeout = '5s'").run()
            let result = try await gates.decide(reservation) { _ in
                // The decision already holds the first operation row. The unrelated candidate must
                // still be able to start and finish on the same single-connection attempt pool.
                await #expect(throws: RecoveryGateError.pending) {
                    try await gates.withExclusiveCandidate(reservation) { _ in throw Failure.interrupted }
                }
                let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))
                let otherDecision = try await gates.withExclusiveCandidate(unrelated, predecessor: digest) { _ in .confirmed }
                #expect(otherDecision == .confirmed)
                return .unchanged
            }
            #expect(result.outcome == .unchanged)
            #expect(try await gates.record(operation.id).attemptID == nil)
            let otherRecord = try await gates.record(other.id)
            #expect(otherRecord.reservation == unrelated && otherRecord.attemptID == nil)
            let otherDigest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(unrelated))
            #expect(otherRecord.winnerDigest == otherDigest)
        }
    }

    @Test
    func sharedEffectsCanBothAcquireDomainUpdateLocks() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let scopes = try RecoveryGateScopes(read: [fixture.child])
            // Pre-create the stable gate rows so both transactions can enter concurrently.
            try await gates.effect(scopes) { _ in }
            try await Self.raceSharedWriters(scopes, on: gates, study: fixture.first)
        }
    }
}


extension RecoveryGateTests {
    @Test
    func ungatedStudyIdentitySurvivesAtomicReplacementAttemptAndRetirement() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let team = try await GroupFixtures.createGroup(on: database).requireId()
            let study = try await StudyFixtures.createStudy(on: database, groupId: team)
            let id = try study.requireId()
            let revision = study.draftRevision
            await #expect {
                try await database.transaction { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await sql.raw("DELETE FROM studies WHERE id = \(bind: id)").run()
                    _ = try await StudyFixtures.createStudy(on: transaction, groupId: team, id: id, title: "Replacement")
                }
            } throws: { error in
                Self.isRetiredIdentityError(error)
            }
            #expect(try await Study.find(id, on: database)?.draftRevision == revision)
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("DELETE FROM studies WHERE id = \(bind: id)").run()
            try await Self.expectRetiredStudyCannotBeRecreated(id, team: team, on: database)
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM recovery_study_identities WHERE study_id = \(bind: id)").run()
            }
            try await Self.expectRetiredStudyCannotBeRecreated(id, team: team, on: database)
        }
    }
}


extension RecoveryGateTests {
    private static func expectMoveRefused(
        _ fixture: Fixture, transaction: any Database, second: any SQLDatabase
    ) async throws {
        let first = try #require(transaction as? any SQLDatabase)
        let firstPID = try #require(try await first.raw("SELECT pg_backend_pid() AS pid").first())
        let secondPID = try #require(try await second.raw("SELECT pg_backend_pid() AS pid").first())
        #expect(try firstPID.decode(column: "pid", as: Int32.self) != secondPID.decode(column: "pid", as: Int32.self))
        // Both callbacks have passed their admission check. The second connection bypasses the scope repo.
        await #expect(throws: (any Error).self) {
            try await second.raw("UPDATE studies SET group_id = \(bind: fixture.other) WHERE id = \(bind: fixture.first)").run()
        }
    }

    @Test
    func directOwnershipChangeCannotRaceClaimOrOrdinaryEffect() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let serving = try #require(app.db as? any SQLDatabase)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            let reservation = try await confirmed(operation, on: gates)
            let result = try await gates.decide(reservation) { transaction in
                try await Self.expectMoveRefused(fixture, transaction: transaction, second: serving)
                return .unchanged
            }
            try await gates.seal(reservation, verifiedResult: result)
            try await gates.effect(RecoveryGateScopes(read: [fixture.child])) { transaction in
                try await Self.expectMoveRefused(fixture, transaction: transaction, second: serving)
            }
            #expect(try await Study.find(fixture.first, on: app.db)?.$group.id == fixture.team)
        }
    }

    @Test
    func retiredReadDependencyCannotBeRecreatedDuringOrdinaryAdmissionOrPendingDecision() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let database = app.db
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await gates.effect(RecoveryGateScopes(read: [fixture.child])) { transaction in
                    try await Self.retireOnSecondConnection(fixture.first, team: fixture.team, admittedOn: transaction, database: database)
                    return true
                }
            }
            let operation = try fixture.operation(team: fixture.team, read: [fixture.sibling])
            let reservation = try await confirmed(operation, on: gates)
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await gates.decide(reservation) { transaction in
                    try await Self.retireOnSecondConnection(fixture.second, team: fixture.team, admittedOn: transaction, database: database)
                    return .unchanged
                }
            }
            #expect(try await gates.record(operation.id).outbox == nil)
            let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
            try await gates.rejectMissing(reservation, result: rejected)
            try await gates.seal(reservation, verifiedResult: rejected)
            #expect(try await gates.record(operation.id).outbox == rejected)
            #expect(try await gates.record(operation.id).sealed)
            try await Self.expectRetiredStudyCannotBeRecreated(fixture.second, team: fixture.team, on: database)
        }
    }
}


extension RecoveryGateTests {
    @Test
    func abandonedSealedRetryRemainsUnresolvedAfterRestart() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            let reservation = try await confirmed(operation, on: gates)
            let result = try await gates.decide(reservation) { _ in .unchanged }
            try await gates.seal(reservation, verifiedResult: result)
            let dispatch = UUID()
            // Simulate process loss at the committed dispatch boundary without invoking any external callback.
            let digest = RecoveryJournalEncoding.digest(try RecoveryJournalEncoding.encode(reservation))
            try await gates.transaction { _, sql in
                let row = try #require(try await sql.raw("""
                    SELECT public.trove_recovery_candidate(
                        'start', \(bind: fixture.writer.environmentID), \(bind: fixture.writer.datasetGeneration),
                        \(bind: gates.databaseEpoch), \(bind: operation.scopes.json)::text::jsonb,
                        \(bind: operation.id), \(bind: operation.requestBytes), 1, \(bind: digest), \(bind: dispatch), NULL
                    ) AS status
                    """)
                    .first())
                try #require(try row.decode(column: "status", as: String.self) == "verify:" + digest.base64EncodedString())
            }
            try await TestDatabase.withRestartedApplication(app) { restarted in
                let reopened = try fixture.repository(for: restarted)
                let record = try await reopened.record(operation.id)
                #expect(record.sealed && record.attemptID == dispatch && !record.attemptQuiesced)
                await #expect(throws: RecoveryGateError.pending) {
                    try await reopened.withExclusiveCandidate(reservation) { _ in throw Failure.interrupted }
                }
                await #expect(throws: RecoveryGateError.inactive) { try await reopened.transition(.fence) }
                try await reopened.effect(RecoveryGateScopes(read: [.team(fixture.other)])) { _ in }
            }
        }
    }
}
