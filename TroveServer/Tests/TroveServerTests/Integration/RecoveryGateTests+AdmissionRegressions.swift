// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension RecoveryGateTests {
    // Exercise the actual common provisioning statements without requiring a host psql binary.
    private static func reapplyRecoveryRevocations(on sql: any SQLDatabase, role: String) async throws {
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { location, _ in location.deletingLastPathComponent() }
        let script = try String(contentsOf: root.appendingPathComponent("TroveInfrastructure/database-operator/grant-runtime.sql"), encoding: .utf8)
        let start = try #require(script.range(of: "-- Recovery gates remain private to the installer, including after a restore without ACLs.\n"))
        let end = try #require(script[start.upperBound...].range(of: "\n\\if :cleanup_mode"))
        let statements = script[start.upperBound..<end.lowerBound].split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        try #require(statements.count == 3)
        for statement in statements {
            let suffix = try #require(statement.range(of: ":\"runtime_name\""))
            try #require(suffix.upperBound == statement.endIndex)
            try await sql.raw("\(unsafeRaw: String(statement[..<suffix.lowerBound]))\(ident: role)").run()
        }
    }

    @Test(arguments: [DatabaseRuntimePrivileges.Mode.serving, .cleanup])
    func restoredFunctionACLsArePrivateAfterRuntimeProvisioning(mode: DatabaseRuntimePrivileges.Mode) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: mode) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            // Restoring with --no-acl gives functions their default PUBLIC execution privilege.
            try await fixture.admin.raw("""
                GRANT EXECUTE ON FUNCTION public.trove_recovery_inactive(), public.trove_recovery_environment(text, uuid, uuid, bigint, bigint),
                    public.trove_recovery_gate(text, uuid, uuid, bigint, jsonb, uuid, bytea, bytea),
                    public.trove_recovery_candidate(text, uuid, uuid, bigint, jsonb, uuid, bytea, bigint, bytea, uuid, bytea),
                    public.trove_recovery_study_ownership(), public.trove_recovery_study_identity_history(),
                    public.trove_recovery_artifact_retirement(), public.trove_recovery_source_retirement_commit(),
                    public.trove_recovery_browser_commit() TO PUBLIC
                """)
                .run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
            try await fixture.admin.raw("""
                GRANT SELECT ON public.recovery_operations, public.recovery_reservation_winners, public.recovery_browser_transfers
                TO \(ident: fixture.role)
                """)
                .run()
            try await fixture.admin.raw("""
                GRANT EXECUTE ON FUNCTION public.trove_recovery_study_ownership(), public.trove_recovery_source_retirement_commit(),
                    public.trove_recovery_browser_commit() TO \(ident: fixture.role)
                """)
                .run()
            try await Self.reapplyRecoveryRevocations(on: fixture.admin, role: fixture.role)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            try await fixture.admin.raw("ALTER TABLE public.stored_artifacts DISABLE TRIGGER recovery_artifact_retirement").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
            try await fixture.admin.raw("ALTER TABLE public.stored_artifacts ENABLE ALWAYS TRIGGER recovery_artifact_retirement").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
        }
    }

    @Test
    func unencodableReservationDoesNotRegisterPendingScopes() async throws {
        try await TestApp.withApp(postgresConnectionsPerEventLoop: 1) { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let write: [RecoveryScopeID] = [.team(fixture.team)]
            let empty = try RecoveryJournalEncoding.encode(RecoveryJournalScopes(read: [], write: write)).count
            let one = try RecoveryJournalEncoding.encode(RecoveryJournalScopes(read: [fixture.child], write: write)).count
            // Each additional study contributes the same number of bytes, plus its comma.
            let count = (RecoveryJournalEncoding.maximumBytes - empty + 1) / (one - empty + 1)
            let read = Set((0..<count).map { _ in RecoveryScopeID.study(team: fixture.team, study: UUID()) })
            let operation = try fixture.operation(team: fixture.team, read: read)
            let reservation = try operation.reservation(binding: fixture.writer, sequence: UInt64(Int64.max))
            #expect(throws: RecoveryJournalError.invalidRecord) { try RecoveryJournalEncoding.encode(reservation) }
            let sql = try #require(gates.database as? any SQLDatabase)
            // Bound the regression even if a broken registration sends the oversized closure to PostgreSQL.
            try await sql.raw("SET statement_timeout = '5s'").run()
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await gates.register(operation) { _ in throw Failure.interrupted }
            }
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_pending").all().isEmpty)
            #expect(try await sql.raw("SELECT scope_id FROM recovery_scopes").all().isEmpty)
            try await gates.effect(RecoveryGateScopes(read: [.team(fixture.team)])) { _ in }
        }
    }
}


extension RecoveryGateTests {
    private static func contendCompletion(
        _ reservation: RecoveryJournalReservation,
        unrelated: RecoveryJournalReservation,
        writerLock: Bool,
        interrupted: Bool,
        on gates: RecoveryGateRepository
    ) async throws {
        let arrival = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let exiting = AsyncStream<Void>.makeStream()
        let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))
        let task = Task {
            defer { arrival.continuation.finish() }
            return try await gates.withExclusiveCandidate(reservation) { _ in
                arrival.continuation.yield(())
                for await _ in release.stream { break }
                exiting.continuation.finish()
                if interrupted { throw Failure.interrupted }
                return .confirmed
            }
        }
        do {
            var reached = arrival.stream.makeAsyncIterator()
            try #require(await reached.next() != nil)
            let token = try #require(try await gates.record(reservation.operationID).attemptID)
            try await gates.transaction { _, sql in
                try await lockCompletion(reservation, writerLock: writerLock, on: sql)
                release.continuation.finish()
                var exited = exiting.stream.makeAsyncIterator()
                _ = await exited.next()
                // Keep the conflict in place across several completion retry intervals.
                try await Task.sleep(for: .milliseconds(250))
                let active = try await gates.record(reservation.operationID)
                #expect(active.attemptID == token && !active.attemptQuiesced)
                if writerLock {
                    await #expect(throws: RecoveryGateError.pending) {
                        try await gates.withExclusiveCandidate(unrelated, predecessor: digest) { _ in throw Failure.interrupted }
                    }
                } else {
                    #expect(try await gates.withExclusiveCandidate(unrelated, predecessor: digest) { _ in .confirmed } == .confirmed)
                }
                try await gates.effect(RecoveryGateScopes(read: [.team(unrelated.operation.membership.teamID)])) { _ in }
            }
            if interrupted {
                await #expect(throws: Failure.interrupted) { try await task.value }
                let quiesced = try await gates.record(reservation.operationID)
                #expect(quiesced.attemptID == token && quiesced.attemptQuiesced)
                try #require(try await gates.withExclusiveCandidate(reservation) { _ in .confirmed } == .confirmed)
            } else {
                #expect(try await task.value == .confirmed)
            }
            #expect(await reached.next() == nil, "Completion must not repeat the journal callback")
            #expect(try await gates.record(reservation.operationID).attemptID == nil)
        } catch {
            release.continuation.finish()
            _ = await task.result
            throw error
        }
    }

    private static func lockCompletion(_ reservation: RecoveryJournalReservation, writerLock: Bool, on sql: any SQLDatabase) async throws {
        if writerLock {
            try await sql.raw("SELECT singleton FROM recovery_writer_attempts FOR UPDATE").run()
        } else {
            try await sql.raw("SELECT operation_id FROM recovery_operations WHERE operation_id = \(bind: reservation.operationID) FOR UPDATE")
                .run()
        }
    }

    private static func sealedCandidate(
        _ operation: RecoveryGateOperation, sequence: UInt64, on gates: RecoveryGateRepository
    ) async throws -> RecoveryJournalReservation {
        _ = try await gates.register(operation) { _ in }
        let reservation = try operation.reservation(binding: gates.writer, sequence: sequence)
        let prior = try await gates.confirmedWinners(for: gates.writer, from: 1, limit: 1).first
        _ = try await gates.withExclusiveCandidate(reservation, predecessor: prior) { _ in .confirmed }
        let result = try await gates.decide(reservation) { _ in .unchanged }
        try await gates.seal(reservation, verifiedResult: result)
        return reservation
    }

    @Test(arguments: [true, false], [true, false])
    func candidateCompletionRetriesContention(writerLock: Bool, interrupted: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let reservation = try await Self.sealedCandidate(fixture.operation(team: fixture.team), sequence: 1, on: gates)
            let unrelated = try await Self.sealedCandidate(fixture.operation(team: fixture.other), sequence: 2, on: gates)
            let attempt = try #require(gates.attemptPool?.database as? any SQLDatabase)
            try await attempt.raw("SET statement_timeout = '5s'").run()
            try await Self.contendCompletion(reservation, unrelated: unrelated, writerLock: writerLock, interrupted: interrupted, on: gates)
            try await gates.transition(.fence)
        }
    }
}


extension RecoveryGateTests {
    @Test(arguments: [DatabaseRuntimePrivileges.Mode.serving, .cleanup])
    func inactiveRuntimeRequiresPrivateConfirmationOfAnEmptyAuthority(mode: DatabaseRuntimePrivileges.Mode) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: mode) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.trove_recovery_inactive() TO PUBLIC").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
            try await fixture.admin.raw("REVOKE EXECUTE ON FUNCTION public.trove_recovery_inactive() FROM PUBLIC").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)

            let authority = Fixture()
            let gates = try await authority.install(on: fixture.operatorApp)
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
            try await gates.transition(.fence)
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
            try await gates.transition(.activate)
            _ = try await gates.register(authority.operation(team: authority.team)) { _ in }
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
        }
    }

    @Test
    func oversizedResultCannotRegisterEvenWhenReservationFits() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let request = RecoveryMembershipOperation(
                action: .remove,
                teamID: fixture.team,
                membershipID: UUID(),
                principalID: UUID(),
                predecessorRole: .researcher,
                predecessorVersion: 1,
                invitationIDs: (0..<RecoveryMembershipOperation.maximumRevocations).map { _ in UUID() },
                grantIDs: [UUID()]
            )
            let scopes = try RecoveryGateScopes(write: [.team(fixture.team), fixture.child])
            let operation = try RecoveryGateOperation(id: UUID(), request: request, scopes: scopes)
            _ = try RecoveryJournalEncoding.encode(operation.reservation(binding: fixture.writer, sequence: 1))
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await gates.register(operation) { _ in throw Failure.interrupted }
            }
            #expect(try await gates.pendingMembership(in: fixture.team) == nil)
            let sql = try #require(gates.database as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
        }
    }
}
