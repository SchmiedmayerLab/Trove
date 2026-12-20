// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "SQLite fixture"))
struct SQLiteRecoveryGateTests {
    @Test
    func noEmulatedRecoveryAuthority() async throws {
        try await TestApp.withApp { app, _ in
            let writer = RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: UUID(), writerEpoch: 1)
            let gates = RecoveryGateRepository(writer: writer, database: app.db)
            await #expect(throws: RecoveryGateError.unsupportedDatabase) { try await gates.transition(.bootstrap) }
        }
    }
}


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryGateTests {
    enum Failure: Error { case interrupted }

    struct Fixture: Sendable {
        let team = UUID()
        let other = UUID()
        let first = UUID()
        let second = UUID()
        let writer = RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: UUID(), writerEpoch: 1)

        var child: RecoveryGateScopes.Key { .study(team: team, study: first) }
        var sibling: RecoveryGateScopes.Key { .study(team: team, study: second) }

        func repository(for app: Application) throws -> RecoveryGateRepository {
            let database = app.db
            let attempts = try RecoveryGateAttemptPool.open(for: app, servingDatabase: database)
            return RecoveryGateRepository(writer: writer, database: database, attemptPool: attempts)
        }

        func install(on app: Application) async throws -> RecoveryGateRepository {
            let database = app.db
            try await GroupFixtures.createGroup(on: database, id: team)
            try await GroupFixtures.createGroup(on: database, id: other, name: "Other")
            try await StudyFixtures.createStudy(on: database, groupId: team, id: first)
            try await StudyFixtures.createStudy(on: database, groupId: team, id: second)
            let gates = try repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            return gates
        }

        func operation(team owner: UUID, read: Set<RecoveryScopeID> = [], id: UUID = UUID()) throws -> RecoveryGateOperation {
            try RecoveryGateOperation(
                id: id,
                request: .init(
                    action: .remove,
                    teamID: owner,
                    membershipID: UUID(),
                    principalID: UUID(),
                    predecessorRole: .researcher,
                    predecessorVersion: 1
                ),
                scopes: RecoveryGateScopes(read: read, write: [.team(owner)])
            )
        }

        func probe(_ key: RecoveryScopeID) throws -> RecoveryGateSQLProbe {
            try RecoveryGateSQLProbe(scopes: RecoveryGateScopes(write: [key]))
        }
    }

    @Test
    func pendingStudySurvivesReopeningAndAllowsSiblingAndOtherTeam() async throws {
        try await TestApp.withApp(repeatableReadDefault: true) { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let first = try fixture.probe(fixture.child)
            try await first.register(on: gates)

            try await TestDatabase.withRestartedApplication(app) { restarted in
                let reopened = try fixture.repository(for: restarted)
                #expect(try await first.pendingCount(on: reopened) == 2)
                #expect(first.scopes.read == [.team(fixture.team)])
                try await first.register(on: reopened) { _ in throw Failure.interrupted }
                await #expect(throws: RecoveryGateError.pending) {
                    try await reopened.effect(RecoveryGateScopes(read: [fixture.child])) { _ in }
                }
                await #expect(throws: RecoveryGateError.pending) {
                    try await reopened.register(fixture.operation(team: fixture.team)) { _ in }
                }
                try await reopened.effect(RecoveryGateScopes(read: [.team(fixture.team), fixture.sibling])) { _ in }
                try await fixture.probe(fixture.sibling).register(on: reopened)
                _ = try await reopened.register(fixture.operation(team: fixture.other)) { _ in }
                await #expect(throws: RecoveryGateError.inactive) { try await reopened.transition(.fence) }
            }
        }
    }

    @Test
    func parentBlocksChildrenAndRetryCannotChangeScopeOrRequest() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let parent = try fixture.operation(team: fixture.team)
            _ = try await gates.register(parent) { _ in }
            await #expect(throws: RecoveryGateError.pending) {
                try await fixture.probe(fixture.child).register(on: gates)
            }
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.effect(RecoveryGateScopes(read: [fixture.sibling])) { _ in }
            }
            await #expect(throws: RecoveryGateError.mismatch) {
                try await gates.register(fixture.operation(team: fixture.other, id: parent.id)) { _ in }
            }
            let changed = try fixture.operation(team: fixture.team, id: parent.id)
            await #expect(throws: RecoveryGateError.mismatch) { try await gates.register(changed) { _ in } }
            try await gates.effect(RecoveryGateScopes(read: [.team(fixture.other)])) { _ in }
        }
    }

    @Test
    func locksCoverEnvironmentParentAndChildUntilCommit() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let scopes = try RecoveryGateScopes(read: [fixture.child], write: [fixture.child])
            #expect(scopes.write == [fixture.child])
            #expect(scopes.read == [.team(fixture.team)])
            try await gates.effect(scopes) { _ in }
            let sql = try #require(app.db as? any SQLDatabase)
            try await gates.effect(scopes) { _ in
                // A second connection can share the ancestor, but cannot write it or even share the child.
                let shared = try await sql.raw("SELECT scope_id FROM recovery_scopes FOR SHARE SKIP LOCKED").all()
                #expect(shared.count == 1)
                #expect(try shared.first?.decode(column: "scope_id", as: UUID.self) == fixture.team)
                #expect(try await sql.raw("SELECT scope_id FROM recovery_scopes FOR UPDATE SKIP LOCKED").all().isEmpty)
                #expect(try await sql.raw("SELECT singleton FROM recovery_environment FOR UPDATE SKIP LOCKED").all().isEmpty)
                try await gates.effect(RecoveryGateScopes(read: [fixture.sibling])) { _ in }
            }
            #expect(try await sql.raw("SELECT scope_id FROM recovery_scopes FOR UPDATE NOWAIT").all().count == 3)
        }
    }

    @Test
    func racingParentAndChildCannotBothRegister() async throws {
        try await TestApp.withApp(repeatableReadDefault: true) { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            try await gates.effect(RecoveryGateScopes(read: [fixture.child])) { _ in }
            @Sendable
            func reserve(_ key: RecoveryGateScopes.Key) async throws -> Bool {
                do {
                    try await fixture.probe(key).register(on: gates)
                    return true
                } catch RecoveryGateError.pending {
                    return false
                }
            }
            async let parent = reserve(.team(fixture.team))
            async let child = reserve(fixture.child)
            let outcomes = try await [parent, child]
            #expect(outcomes == [true, false] || outcomes == [false, true])
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().count == 1)
        }
    }

    @Test
    func invalidParentAndFailedPreflightLeaveNoPartialReservation() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let wrong = try fixture.probe(.study(team: fixture.other, study: fixture.first))
            await #expect(throws: RecoveryGateError.invalid) { try await wrong.register(on: gates) }
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            await #expect(throws: Failure.interrupted) {
                try await gates.register(operation) { _ in throw Failure.interrupted }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_pending").all().isEmpty)
            _ = try await gates.register(operation) { _ in }
        }
    }

    @Test
    func replacementRequiresFenceAndRejectsStaleWriter() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let scopes = try RecoveryGateScopes(read: [fixture.child])
            await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.replace(epoch: 2)) }
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.inactive) { try await gates.effect(scopes) { _ in } }
            await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.replace(epoch: 1)) }
            try await gates.transition(.replace(epoch: 2))
            let next = RecoveryJournalBinding(
                environmentID: fixture.writer.environmentID, datasetGeneration: fixture.writer.datasetGeneration, writerEpoch: 2
            )
            let replacement = RecoveryGateRepository(writer: next, database: app.db)
            await #expect(throws: RecoveryGateError.inactive) { try await replacement.effect(scopes) { _ in } }
            try await replacement.transition(.activate)
            await #expect(throws: RecoveryGateError.inactive) { try await gates.effect(scopes) { _ in } }
            await #expect(throws: RecoveryGateError.inactive) {
                try await gates.register(fixture.operation(team: fixture.team, read: [fixture.child])) { _ in }
            }
            try await replacement.effect(scopes) { _ in }
        }
    }
}


extension RecoveryGateTests {
    @Test
    func ambiguousAttemptKeepsCanonicalCandidateAndAllowsOnlyExactRetry() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.child])
            _ = try await gates.register(operation) { _ in }
            let first = try operation.reservation(binding: fixture.writer, sequence: 1)
            let next = try operation.reservation(binding: fixture.writer, sequence: 2)
            await #expect(throws: Failure.interrupted) {
                try await gates.withExclusiveCandidate(first) { _ in
                    let sql = try #require(app.db as? any SQLDatabase)
                    #expect(try await sql.raw("SELECT singleton FROM recovery_environment FOR UPDATE NOWAIT").all().count == 1)
                    #expect(try await sql.raw("SELECT scope_id FROM recovery_scopes FOR UPDATE NOWAIT").all().count == 2)
                    #expect(try await sql.raw("SELECT operation_id FROM recovery_operations FOR UPDATE NOWAIT").all().count == 1)
                    #expect(try await gates.record(operation.id).attemptID != nil)
                    throw Failure.interrupted
                }
            }
            let pending = try await gates.record(operation.id)
            #expect(pending.reservation == first && pending.winnerDigest == nil && pending.attemptQuiesced)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await gates.withExclusiveCandidate(next) { _ in .confirmed }
            }
            let winner = try fixture.operation(team: fixture.other).reservation(binding: fixture.writer, sequence: 1)
            #expect(try await gates.withExclusiveCandidate(first) { _ in .occupied(winner) } == .occupied(winner))
            #expect(try await gates.record(operation.id).winnerDigest == RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner)))
            let previous = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner))
            #expect(try await gates.withExclusiveCandidate(next, predecessor: previous) { _ in .confirmed } == .confirmed)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await gates.withExclusiveCandidate(first) { _ in .occupied(winner) }
            }
        }
    }

    @Test
    func outboxRollsBackWithEffectAndOnlyExactSealReopensOneTeam() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let operation = try fixture.operation(team: fixture.team, read: [fixture.sibling])
            _ = try await gates.register(fixture.operation(team: fixture.other)) { _ in }
            _ = try await gates.register(operation) { _ in }
            let reservation = try operation.reservation(binding: fixture.writer, sequence: 1)
            await #expect(throws: RecoveryGateError.invalid) {
                try await gates.decide(reservation) { _ in .unchanged }
            }
            _ = try await gates.withExclusiveCandidate(reservation) { _ in .confirmed }
            let marker = UUID()
            await #expect(throws: Failure.interrupted) {
                try await gates.decide(reservation) { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await sql.raw("UPDATE studies SET draft_revision = \(bind: marker) WHERE id = \(bind: fixture.second)").run()
                    throw Failure.interrupted
                }
            }
            #expect(try await Study.find(fixture.second, on: app.db)?.draftRevision != marker)
            #expect(try await gates.record(operation.id).outbox == nil)
            let result = try await gates.decide(reservation) { _ in .unchanged }
            let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
            await #expect(throws: RecoveryGateError.invalid) { try await gates.seal(reservation, verifiedResult: rejected) }
            await #expect(throws: RecoveryGateError.pending) { try await gates.effect(operation.scopes) { _ in } }
            try await gates.seal(reservation, verifiedResult: result)
            try await gates.seal(reservation, verifiedResult: result)
            #expect(try await gates.record(operation.id).outbox == result)
            try await gates.effect(operation.scopes) { _ in }
            await #expect(throws: RecoveryGateError.pending) { try await gates.effect(RecoveryGateScopes(read: [.team(fixture.other)])) { _ in } }
            _ = try await gates.register(fixture.operation(team: fixture.team)) { _ in }
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.seal(reservation, verifiedResult: result) { _ in throw Failure.interrupted }
            }
        }
    }

    @Test
    func runtimeCannotWritePendingOrOpenGates() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let authority = Fixture()
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM public.recovery_pending WHERE false").run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    SELECT public.trove_recovery_environment(
                        'fence', \(bind: authority.writer.environmentID), \(bind: authority.writer.datasetGeneration), 1, 1
                    )
                    """)
                    .run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("SELECT singleton FROM public.recovery_writer_attempts FOR UPDATE").run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM public.recovery_study_identities WHERE study_id = \(bind: authority.first)").run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("SELECT public.trove_recovery_candidate('start', NULL, NULL, 1, NULL, NULL, NULL, 1, NULL, NULL, NULL)").run()
            }
            try await fixture.admin.raw("GRANT UPDATE (sealed) ON recovery_operations TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("REVOKE UPDATE (sealed) ON recovery_operations FROM \(ident: fixture.role)").run()
            try await fixture.admin.raw("GRANT SELECT ON recovery_writer_attempts TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("REVOKE SELECT ON recovery_writer_attempts FROM \(ident: fixture.role)").run()
            try await fixture.admin.raw("""
                GRANT EXECUTE ON FUNCTION public.trove_recovery_environment(text, uuid, uuid, bigint, bigint) TO \(ident: fixture.role)
                """)
                .run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test
    func runtimeRejectsDisabledStudyOwnershipGuard() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.studies DISABLE TRIGGER recovery_study_ownership").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.studies ENABLE ALWAYS TRIGGER recovery_study_ownership").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT SELECT (study_id) ON recovery_study_identities TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("REVOKE SELECT (study_id) ON recovery_study_identities FROM \(ident: fixture.role)").run()
            try await fixture.admin.raw("ALTER TABLE public.recovery_study_identities DISABLE TRIGGER recovery_study_identity_no_mutation").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.recovery_study_identities ENABLE ALWAYS TRIGGER recovery_study_identity_no_mutation")
                .run()
        }
    }
}
