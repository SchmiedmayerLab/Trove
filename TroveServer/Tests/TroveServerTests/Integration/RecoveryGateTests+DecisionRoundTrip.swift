// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryGateTests {
    enum DecisionKind: CaseIterable, Equatable, Sendable {
        case rejected
        case unchanged
        case restricted
    }

    private static func reserveRemoval(
        _ member: TeamMemberRecord, fixture: Fixture, on gates: RecoveryGateRepository
    ) async throws -> (RecoveryJournal, RecoveryJournalReservation) {
        let operation = try RecoveryGateOperation(
            id: UUID(),
            request: .init(
                action: .remove,
                teamID: fixture.team,
                membershipID: member.id,
                principalID: UUID(),
                predecessorRole: .researcher,
                predecessorVersion: 1
            ),
            scopes: RecoveryGateScopes(read: [fixture.child], write: [.team(fixture.team)])
        )
        let journal = try RecoveryJournal(
            store: JournalTestStore(),
            reservationAuthority: gates,
            binding: fixture.writer,
            epochStarts: [.init(epoch: 1, firstSequence: 1)]
        )
        _ = try await gates.register(operation) { _ in }
        let reservation = try operation.reservation(binding: fixture.writer, sequence: 1)
        #expect(try await journal.reserve(reservation) == .confirmed)
        #expect(try await journal.readReservation(at: 1) == reservation)
        return (journal, reservation)
    }

    private static func removeMember(
        _ member: TeamMemberRecord, event: AuditEvent, kind: DecisionKind, on transaction: any Database
    ) async throws -> RecoveryJournalResult.Outcome {
        try #require(try await TeamRows.lock(member.groupID, on: transaction) != nil)
        let locked = try #require(try await TeamMembershipRepository.lock(member.id, in: member.groupID, on: transaction))
        let removed = try await TeamMembershipRepository.remove(locked, by: event.context.actor, on: transaction)
        let removedAt = try #require(removed.removedAt)
        try await AuditRepository.recordMutation(event, on: transaction)
        let sql = try #require(transaction as? any SQLDatabase)
        #expect(try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: event.id)").all().count == 1)
        switch kind {
        case .rejected: return .rejected
        case .unchanged: return .unchanged
        case .restricted:
            return .restricted(.init(
                state: .removed,
                resultingVersion: 2,
                effectiveAtMicroseconds: Int64((removedAt.timeIntervalSince1970 * 1_000_000).rounded()),
                auditID: event.id,
                invitations: [],
                grants: []
            ))
        }
    }

    private static func expectRemovalState(
        _ member: TeamMemberRecord, event: AuditEvent, result: RecoveryJournalResult, kind: DecisionKind, on database: any Database
    ) async throws {
        let persisted = try #require(try await TeamMembershipRepository.find(member.id, in: member.groupID, on: database))
        let sql = try #require(database as? any SQLDatabase)
        let audit = try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: event.id)").all()
        switch kind {
        case .rejected, .unchanged:
            #expect(result.outcome == (kind == .rejected ? .rejected : .unchanged))
            #expect(persisted.removedAt == nil && persisted.role == member.role)
            #expect(audit.isEmpty)
        case .restricted:
            let removedAt = try #require(persisted.removedAt)
            #expect(result.outcome == .restricted(.init(
                state: .removed,
                resultingVersion: 2,
                effectiveAtMicroseconds: Int64((removedAt.timeIntervalSince1970 * 1_000_000).rounded()),
                auditID: event.id,
                invitations: [],
                grants: []
            )))
            #expect(audit.count == 1)
        }
    }

    private static func sealAndVerify(
        _ result: RecoveryJournalResult, reservation: RecoveryJournalReservation, journal: RecoveryJournal, gates: RecoveryGateRepository
    ) async throws {
        let pending = try await gates.record(reservation.operationID)
        let committed = try #require(pending.outbox)
        #expect(pending.reservation == reservation && !pending.sealed)
        #expect(committed == result)
        let sql = try #require(gates.database as? any SQLDatabase)
        let outbox = try #require(try await sql.raw("""
            SELECT outbox FROM recovery_operations WHERE operation_id = \(bind: reservation.operationID)
            """)
            .first())
        #expect(try outbox.decode(column: "outbox", as: Data.self) == RecoveryJournalEncoding.encode(result))
        try await journal.seal(committed, for: reservation)
        let verified = try #require(try await journal.readResult(for: reservation))
        #expect(verified == result)
        try await gates.seal(reservation, verifiedResult: verified)
        #expect(try await gates.record(reservation.operationID).sealed)
        #expect(try await journal.history(minimumTip: 1).entries == [.init(reservation: reservation, result: result)])
        try await gates.effect(RecoveryGateScopes(journal: reservation.scopes)) { _ in }
    }

    @Test(arguments: DecisionKind.allCases)
    func decisionRoundTripCommitsOnlyRestrictedEffects(_ kind: DecisionKind) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let actor = AuditActor(issuer: "https://identity.example/realm", subject: "synthetic-admin")
            let member = try await app.db.transaction { transaction in
                try await TeamMembershipRepository.insert(
                    .init(issuer: actor.issuer, subject: "synthetic-member"),
                    role: .researcher,
                    in: fixture.team,
                    at: Date(),
                    on: transaction
                )
            }
            let (journal, reservation) = try await Self.reserveRemoval(member, fixture: fixture, on: gates)
            let event = AuditEvent(
                context: .init(actor: actor),
                action: .teamMemberRemoved,
                scope: .group(groupID: fixture.team),
                target: .init(id: member.id)
            )
            let result = try await gates.decide(reservation) { transaction in
                try await Self.removeMember(member, event: event, kind: kind, on: transaction)
            }
            try await Self.expectRemovalState(member, event: event, result: result, kind: kind, on: app.db)
            try await Self.sealAndVerify(result, reservation: reservation, journal: journal, gates: gates)
        }
    }
}
