// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoverySourceRetirementTests {
    enum IncorrectDecision: String, Sendable, CaseIterable {
        case missingAudit, wrongAudit, wrongTime, wrongScope
    }

    private static func incorrectEffect(
        _ request: RecoverySourceRetirement, state: RecoverySourceRetirement.State, fault: IncorrectDecision, on transaction: any Database
    ) async throws -> RecoverySourceRetirementEffect {
        if fault == .missingAudit {
            let sql = try #require(transaction as? any SQLDatabase)
            if let installation = state.installation {
                try await sql.raw("""
                    UPDATE source_installations SET revoked_at = GREATEST(clock_timestamp(), created_at)
                    WHERE participant_id = \(bind: request.participantID) AND registration_id = \(bind: installation.registrationID)
                    """)
                    .run()
            } else {
                try await sql.raw("""
                    UPDATE source_bindings SET revoked_at = GREATEST(clock_timestamp(), created_at) WHERE id = \(bind: request.sourceID)
                    """)
                    .run()
            }
            return .init(effectiveAtMicroseconds: try await RecoverySourceRetirement.time(state, revoked: true, on: transaction), auditID: UUID())
        }
        let effect = try await request.apply(state, context: ClinicalEventStoreTests.participant.auditContext, on: transaction)
        return .init(
            effectiveAtMicroseconds: effect.effectiveAtMicroseconds + (fault == .wrongTime ? 1 : 0),
            auditID: fault == .wrongAudit ? UUID() : effect.auditID
        )
    }

    @Test(arguments: IncorrectDecision.allCases, [false, true])
    func databaseRejectsIncompleteOrMismatchedDecision(fault: IncorrectDecision, sourceWide: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let first = try await Self.register(.healthKit, on: app)
            let sibling = try await Self.register(.sensorKit, on: app)
            let operation = try await gates.transaction { transaction, _ in
                let state = RecoverySourceRetirement.State(source: first.source, installation: sourceWide ? nil : first.installation)
                let request = try await RecoverySourceRetirement.capture(state, principal: fixture.principal, on: transaction)
                return try RecoveryGateOperation(
                    id: UUID(), request: .sourceRetirement(request), scopes: RecoveryGateScopes(write: [request.scope])
                )
            }
            let record = try await gates.register(operation) { _ in }
            let runtime = try RecoveryMembershipRuntime(
                gates: gates, store: fixture.store, epochStarts: [.init(epoch: 1, firstSequence: 1)]
            ) { _, _ in fixture.principal }
            let reservation = try await runtime.reserve(record)
            await #expect {
                try await gates.decide(reservation) { transaction in
                    let selected = fault == .wrongScope ? sibling : first
                    let state = RecoverySourceRetirement.State(source: selected.source, installation: sourceWide ? nil : selected.installation)
                    let request = try await RecoverySourceRetirement.capture(state, principal: fixture.principal, on: transaction)
                    let effect = try await Self.incorrectEffect(request, state: state, fault: fault, on: transaction)
                    return .sourceRetired(effect)
                }
            } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            #expect(try await gates.record(record.operation.id).outbox == nil)
            for registration in [first, sibling] {
                let retained = try await app.grove[SourceInstallationService.self].find(registrationID: registration.installation.registrationID)
                #expect(retained == registration)
            }
        }
    }
}
