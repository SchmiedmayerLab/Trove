// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension InferenceConnectionCheckDispatchTests {
    private struct AssignedDefaultCheck: Sendable {
        let group: UUID
        let connection: UUID
        let selection: UUID
        let shared: IntegrationCredentialRepositoryTests.Fixture

        func insertAttempt(on database: any Database) async throws {
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let route = InferenceConnectionCheckSchema.AuditRoute(
                    id: "registered",
                    generation: 1,
                    revision: "reviewed-check",
                    evidenceSHA256: String(repeating: "a", count: 64),
                    allowanceID: "check-pool"
                )
                let proof = LedgerSettlementProof()
                let binding = InferenceConnectionCheckSchema.auditBinding(
                    credential: shared.version, route: route, proof: proof, selectionID: selection, assignmentID: shared.assignment
                )
                let event = AuditEvent(
                    context: InferenceConnectionCheckDispatchTests.actor().auditContext,
                    action: .inferenceConnectionCheckIntent,
                    scope: .group(groupID: group),
                    target: .init(id: connection, version: shared.version.uuidString.lowercased())
                )
                let audit = try await AuditRepository.recordInferenceDispatch(event, binding: binding, on: transaction)
                let clock = try InferenceConnectionCheckSchema.clock(on: sql)
                try await sql.raw("""
                    INSERT INTO inference_connection_check_attempts (
                        audit_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
                        route_id, route_generation, route_revision, evidence_sha256, upstream_allowance_id,
                        reserved_at, reserved_input, reserved_output, settlement_digest
                    ) VALUES (
                        \(bind: audit.id), \(bind: shared.assignment), \(bind: shared.version), \(bind: selection),
                        \(bind: route.id), \(bind: route.generation), \(bind: route.revision), \(bind: route.evidenceSHA256), \(bind: route.allowanceID),
                        \(clock), \(bind: InferenceConnectionCheck.inputTokenLimit), \(bind: InferenceConnectionCheck.outputTokenLimit), \(bind: proof.digest)
                    )
                    """)
                    .run()
            }
        }
    }

    private static func assignedDefaultCheck(
        service: InferenceConnectionService,
        group: UUID,
        shared: IntegrationCredentialRepositoryTests.Fixture,
        revision: UUID,
        sequence: Int64
    ) async throws -> AssignedDefaultCheck {
        try await AuthContext.$current.withValue(Self.actor()) {
            let connection = try await service.create(
                groupID: group, routeID: "registered", label: "Default check", defaultGrant: .init(revision: revision, sequence: sequence)
            )
            let selection = try await Self.selectAssignedCheckCredential(shared, group: group, connection: connection, service: service)
            return .init(group: group, connection: connection, selection: selection, shared: shared)
        }
    }

    private static func verifyDefaultAdmission(on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
        let digest = String(repeating: "a", count: 64)
        let shared = try await InferenceConnectionSelectionTests.sharedCredential(
            routeID: "registered", digest: digest, group: group, database: database
        )
        let service = try await Self.service(
            database: database,
            store: Store(),
            group: group,
            complete: true,
            platformCredentialVault: { _ in
                Issue.record("Database-only test must not open a vault")
                throw InferenceConnectionService.Failure.unavailable
            }
        )
        let (_, access) = try await InferencePlatformDefaultEligibilityTests.platformAccess()
        let initial = try await InferencePlatformDefault.read(on: sql)
        let selected = try await service.setPlatformDefault(.init(
            expectedRevision: initial.revision, routeID: "registered", generation: 1, evidenceSHA256: digest
        ), access: access)
        let grant = try await service.setPlatformDefaultEligibility(.init(
            groupID: group, defaultRevision: selected.revision, expectedSequence: 0, eligible: true
        ), access: access)
        let first = try await Self.assignedDefaultCheck(
            service: service, group: group, shared: shared, revision: selected.revision, sequence: grant.sequence
        )
        let revoke = try await service.setPlatformDefaultEligibility(.init(
            groupID: group, defaultRevision: selected.revision, expectedSequence: grant.sequence, eligible: false
        ), access: access)
        await #expect(throws: (any Error).self) { try await first.insertAttempt(on: database) }

        let regrant = try await service.setPlatformDefaultEligibility(.init(
            groupID: group, defaultRevision: selected.revision, expectedSequence: revoke.sequence, eligible: true
        ), access: access)
        await #expect(throws: (any Error).self) { try await first.insertAttempt(on: database) }
        let stale = try await sql.raw("SELECT audit_id FROM inference_connection_check_attempts").all()
        #expect(stale.isEmpty)

        let current = try await Self.assignedDefaultCheck(
            service: service, group: group, shared: shared, revision: selected.revision, sequence: regrant.sequence
        )
        try await current.insertAttempt(on: database)
        let row = try #require(try await sql.raw("SELECT credential_selection_audit_id FROM inference_connection_check_attempts").first())
        #expect(try row.decode(column: "credential_selection_audit_id", as: UUID.self) == current.selection)
        try await Self.verifyOneAdmissionAfterUnknownOutcome(current, on: database)
    }

    /// An open check blocks the insert guard for ten minutes. Afterwards the guard admits one new check at a time.
    private static func verifyOneAdmissionAfterUnknownOutcome(_ check: AssignedDefaultCheck, on database: any Database) async throws {
        await #expect(throws: (any Error).self) { try await check.insertAttempt(on: database) }
        try await LedgerFixtures.backdate(
            "inference_connection_check_attempts", by: InferenceConnectionCheckSchema.unknownOutcomeBlockSeconds + 1, on: database
        )
        if database is any PostgresDatabase {
            let competing = try await database.transaction { transaction in
                let writer = try #require(transaction as? any SQLDatabase)
                try await check.insertAttempt(on: transaction)
                let waiting = Task { try await check.insertAttempt(on: database) }
                try await Self.waitForAllowanceContention(on: writer)
                return waiting
            }
            await #expect(throws: (any Error).self) { try await competing.value }
        } else {
            try await check.insertAttempt(on: database)
            await #expect(throws: (any Error).self) { try await check.insertAttempt(on: database) }
        }
        let sql = try #require(database as? any SQLDatabase)
        let open = try await sql.raw("SELECT audit_id FROM inference_connection_check_attempts WHERE settled_at IS NULL").all()
        #expect(open.count == 2)
    }

    @Test
    func assignedDefaultAttemptRequiresTheCurrentGrantInTheDatabase() async throws {
        try await TestApp.withApp { app, _ in try await Self.verifyDefaultAdmission(on: app.db) }
    }
}
