// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct InferenceConnectionSelectionTests {
    private static func selectShared(
        _ service: InferenceConnectionService,
        database: any Database,
        group: UUID,
        connection: UUID,
        shared: IntegrationCredentialRepositoryTests.Fixture
    ) async throws -> UUID {
        let previous = try await admitted(service, group: group, connection: connection, database: database)
        #expect(previous.selectionID == nil)
        let wrongVersion = InferenceConnectionService.CredentialSelection.assigned(assignmentID: shared.assignment, versionID: UUID())
        await #expect(throws: InferenceConnectionService.Failure.unavailable) {
            try await service.selectCredential(.init(groupID: group, connectionID: connection, expectedSelectionID: nil, selection: wrongVersion))
        }
        let selection = InferenceConnectionService.CredentialSelection.assigned(assignmentID: shared.assignment, versionID: shared.version)
        let epoch = try #require(try await service.selectCredential(.init(
            groupID: group, connectionID: connection, expectedSelectionID: nil, selection: selection
        )))
        let sql = try #require(database as? any SQLDatabase)
        let row = try await sql.raw("""
            SELECT target_version FROM audit_events WHERE id = \(bind: epoch) AND action = 'inference.credential.selection.changed'
            """)
            .first()
        let audit = try #require(row)
        let fields = try audit.decode(column: "target_version", as: String.self).split(separator: "/")
        #expect(fields.prefix(3).map(String.init) == ["initial", shared.assignment.uuidString.lowercased(), shared.version.uuidString.lowercased()])
        #expect(fields.last.map(String.init) == String(repeating: "a", count: 64))
        let assigned = try await admitted(service, group: group, connection: connection, database: database)
        #expect(assigned.selectionID == epoch && assigned.source.assignmentID == shared.assignment)
        #expect(assigned.source.platformVersionID == shared.version && assigned.source.teamVersionID == nil)
        let metadata = try await service.metadata(groupID: group, connectionID: connection)
        #expect(metadata.status == .ready && metadata.credentialRevision == shared.version && metadata.lastFour == nil)
        return epoch
    }

    private static func admitted(
        _ service: InferenceConnectionService, group: UUID, connection: UUID, database: any Database
    ) async throws -> InferenceConnectionService.ApprovedCredential {
        try await database.transaction {
            try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in
                InferenceConnectionServiceTests.actor().auditContext
            }
        }
    }

    private static func verifyArchivedSelectionAudit(_ epoch: UUID, on sql: any SQLDatabase) async throws {
        let archived = try #require(try await sql.raw("""
            SELECT CAST(id AS TEXT) AS stored_id, target_version FROM audit_events WHERE id = \(bind: epoch)
            """)
                .first())
        let storedID = try archived.decode(column: "stored_id", as: String.self)
        let targetVersion = try archived.decode(column: "target_version", as: String.self)
        let alternate = storedID == storedID.lowercased() ? storedID.uppercased() : storedID.lowercased()
        try #require(alternate != storedID)
        let mixedCaseID = "aBcDeF12-3456-4789-ABcd-ef1234567890"
        var rejected: [SQLQueryString] = [
            "\(bind: alternate)", "\(bind: storedID)", "\(bind: mixedCaseID)", "'not-a-uuid'", "CAST(\(bind: storedID) AS BLOB)",
            "\(bind: storedID + "\0")"
        ]
        let unrelated = UUID().uuidString.lowercased()
        let copy: SQLQueryString = """
            INSERT OR REPLACE INTO audit_events (
                id, occurred_at, actor_issuer, actor_subject, action, scope_kind, group_id, target_id, target_version, outcome, correlation_id
            )
            """
        let fields: SQLQueryString = """
            scope_kind, group_id, target_id, 'fixture-version', outcome, correlation_id FROM audit_events WHERE id = \(bind: epoch)
            """
        try await sql.raw("""
            \(copy) SELECT \(bind: unrelated), occurred_at, actor_issuer, actor_subject, 'inference.connection.created', \(fields)
            """)
                .run()
        // A newly inserted selection cannot reuse any historical audit UUID.
        rejected.append("\(bind: unrelated.uppercased())")
        for value in rejected {
            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    \(copy) SELECT \(value), occurred_at, actor_issuer, actor_subject, action, \(fields)
                    """)
                        .run()
            }
        }
        await #expect(throws: (any Error).self) {
            try await sql.raw("""
                \(copy) SELECT \(bind: alternate), occurred_at, actor_issuer, actor_subject, 'inference.connection.created', \(fields)
                """)
                    .run()
        }
        let history = try await sql.raw("""
            SELECT target_version FROM audit_events WHERE lower(CAST(id AS TEXT)) = \(bind: storedID.lowercased())
            """)
                .all()
        try #require(history.count == 1)
        #expect(try history[0].decode(column: "target_version", as: String.self) == targetVersion)
    }

    @Test
    func selectionPinsVersionAndReturningToTeamDoesNotReuseTheOriginalEpoch() async throws {
        let provider = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let fixtureGroup = try await GroupFixtures.createGroup(on: app.db, id: InferenceConnectionServiceTests.Fixture.teamID, name: "Inference")
            let group = try fixtureGroup.requireId()
            let service = try await InferenceConnectionServiceTests.service(provider, database: app.db) { _ in
                Issue.record("Selecting a shared credential must never open the vault")
                throw InferenceConnectionService.Failure.unavailable
            }
            let reviewed = InferenceConnectionService.ReviewedCredentialRoute(
                id: "registered", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
            )
            let shared = IntegrationCredentialRepositoryTests.Fixture(target: try reviewed.target())
            try await app.db.transaction { try await IntegrationCredentialRepositoryTests.seed(shared, group: group, on: $0) }
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor(investigator: true)) {
                let connection = try await service.create(groupID: group, routeID: reviewed.id, label: "Study authoring")
                let teamVersion = try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-first".utf8))
                _ = try await service.approvePolicy(
                    groupID: group, connectionID: connection, request: .init(
                        routeGeneration: reviewed.generation,
                        routeRevision: "approved-revision",
                        evidenceSHA256: reviewed.evidenceSHA256,
                        validUntil: Date().addingTimeInterval(120),
                        allowedActors: [InferenceConnectionServiceTests.actor().auditContext.actor]
                    )
                )
                let epoch = try await Self.selectShared(service, database: app.db, group: group, connection: connection, shared: shared)

                let restored = try await revokeAndRestore(service, database: app.db, target: (group, connection), shared: shared, epoch: epoch)
                let admitted = try await Self.admitted(service, group: group, connection: connection, database: app.db)
                #expect(admitted.selectionID == restored && admitted.source.revision == teamVersion)
                let sql = try #require(app.db as? any SQLDatabase)
                if sql.dialect.name == "sqlite" {
                    try await Self.verifyArchivedSelectionAudit(epoch, on: sql)
                }
                #expect(provider.starts == 1)
            }
        }
    }

    private func revokeAndRestore(
        _ service: InferenceConnectionService,
        database: any Database,
        target: (group: UUID, connection: UUID),
        shared: IntegrationCredentialRepositoryTests.Fixture,
        epoch: UUID
    ) async throws -> UUID {
        try await database.transaction {
            try await IntegrationCredentialRepository.revokePlatformAssignment(
                shared.grant(group: target.group),
                target: shared.target,
                on: $0,
                refreshAuthority: { IntegrationCredentialRepositoryTests.platformActor }
            )
        }
        let revoked = InferenceConnectionService.CredentialSelection.assigned(assignmentID: shared.assignment, versionID: shared.version)
        await #expect(throws: InferenceConnectionService.Failure.unavailable) {
            try await service.selectCredential(.init(
                groupID: target.group, connectionID: target.connection, expectedSelectionID: epoch, selection: revoked
            ))
        }
        let restored = try await service.selectCredential(.init(
            groupID: target.group, connectionID: target.connection, expectedSelectionID: epoch, selection: .teamOwned
        ))
        #expect(restored != epoch)
        return try #require(restored)
    }
}


extension InferenceConnectionSelectionTests {
    private struct SelectionFixture: Sendable {
        let group: UUID
        let shared: IntegrationCredentialRepositoryTests.Fixture
        let service: InferenceConnectionService
    }

    static func sharedCredential(
        routeID: String, digest: String, group: UUID, database: any Database
    ) async throws -> IntegrationCredentialRepositoryTests.Fixture {
        let reviewed = InferenceConnectionService.ReviewedCredentialRoute(id: routeID, generation: 1, evidenceSHA256: digest)
        let shared = IntegrationCredentialRepositoryTests.Fixture(target: try reviewed.target())
        try await database.transaction { try await IntegrationCredentialRepositoryTests.seed(shared, group: group, on: $0) }
        return shared
    }

    @discardableResult
    static func roundTrip(
        _ service: InferenceConnectionService, group: UUID, connection: UUID, shared: IntegrationCredentialRepositoryTests.Fixture, prior: UUID? = nil
    ) async throws -> UUID {
        let assigned = try #require(try await service.selectCredential(.init(
            groupID: group,
            connectionID: connection,
            expectedSelectionID: prior,
            selection: .assigned(assignmentID: shared.assignment, versionID: shared.version)
        )))
        let restored = try #require(try await service.selectCredential(.init(
            groupID: group, connectionID: connection, expectedSelectionID: assigned, selection: .teamOwned
        )))
        #expect(restored != prior)
        return restored
    }

    private static func selectionFixture(
        _ vault: InferenceConnectionServiceTests.Fixture, database: any Database
    ) async throws -> SelectionFixture {
        let teamID = InferenceConnectionServiceTests.Fixture.teamID
        let group = try await GroupFixtures.createGroup(on: database, id: teamID, name: "Inference").requireId()
        let service = try await InferenceConnectionServiceTests.service(vault, database: database) { _ in
            throw InferenceConnectionService.Failure.unavailable
        }
        let shared = try await Self.sharedCredential(
            routeID: "registered", digest: String(repeating: "a", count: 64), group: group, database: database
        )
        return SelectionFixture(group: group, shared: shared, service: service)
    }

    private static func verifyPendingRotationIsFenced(
        _ fixture: SelectionFixture,
        vault: InferenceConnectionServiceTests.Fixture,
        key: CredentialEncryption,
        connection: UUID,
        prior: UUID
    ) async throws {
        let service = fixture.service
        let group = fixture.group
        let database = service.database
        let target = InferenceConnectionService.CredentialTarget.rotate(connectionID: connection)
        let interrupted = try InferenceConnectionServiceTests.configuredService(vault, database: database, generation: 1, beforePrepare: {
            _ = try await Self.roundTrip(service, group: group, connection: connection, shared: fixture.shared, prior: prior)
        })
        let request = UUID()
        let bytes = Data("synthetic-pending".utf8)
        await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
            try await interrupted.writeCredential(groupID: group, target: target, credential: bytes, requestID: request, authentication: key)
        }
        await #expect(throws: InferenceConnectionService.Failure.unavailable) {
            try await service.writeCredential(groupID: group, target: target, credential: bytes, requestID: request, authentication: key)
        }
        let sql = try #require(database as? any SQLDatabase)
        let pending = try await sql.raw("""
            SELECT credential_selection_audit_id, receipt FROM inference_credential_commands WHERE request_id = \(bind: request)
            """)
            .first()
        let row = try #require(pending)
        #expect(try row.decode(column: "credential_selection_audit_id", as: UUID.self) == prior)
        #expect(try row.decode(column: "receipt", as: String?.self) == nil)
        let versions = try await sql.raw("SELECT id FROM inference_credential_versions").all()
        #expect(versions.count == 1 && vault.starts == 1)
    }

    private static func expectRevoked(
        _ service: InferenceConnectionService,
        request: InferenceConnectionService.CredentialSelectionRequest,
        actor: AuthContext,
        credential: UUID?,
        revoke: @escaping @Sendable (any Database) async throws -> Void
    ) async throws {
        let selecting = try await service.database.transaction { held in
            let sql = try #require(held as? any SQLDatabase)
            if let credential {
                _ = try await sql.raw("SELECT id FROM integration_credentials WHERE id = \(bind: credential) FOR UPDATE").first()
            } else {
                _ = try await sql.raw("""
                    SELECT pg_advisory_xact_lock(hashtext('trove-inference-route-registration'), hashtext('registered'))
                    """)
                    .first()
            }
            let selecting = Task {
                try await AuthContext.$current.withValue(actor) { try await service.selectCredential(request) }
            }
            do {
                try await Self.waitForSelectionLock(on: sql)
                // The change commits with the held transaction, before the selection reads the role.
                try await revoke(held)
            } catch {
                selecting.cancel()
                throw error
            }
            return selecting
        }
        await #expect { try await selecting.value } throws: { ($0 as? ServerError)?.status == .forbidden }
    }

    private static func verifySelectionUnchanged(
        _ fixture: SelectionFixture, request: InferenceConnectionService.CredentialSelectionRequest, assigning: Bool
    ) async throws {
        let sql = try #require(fixture.service.database as? any SQLDatabase)
        let stored = try await sql.raw("""
            SELECT platform_assignment_id, platform_version_id, credential_selection_audit_id
            FROM inference_connections WHERE id = \(bind: request.connectionID)
            """)
            .first()
        let row = try #require(stored)
        #expect(try row.decode(column: "credential_selection_audit_id", as: UUID?.self) == request.expectedSelectionID)
        #expect(try row.decode(column: "platform_assignment_id", as: UUID?.self) == (assigning ? nil : fixture.shared.assignment))
        #expect(try row.decode(column: "platform_version_id", as: UUID?.self) == (assigning ? nil : fixture.shared.version))
        let audits = try await sql.raw("""
            SELECT id FROM audit_events WHERE target_id = \(bind: request.connectionID) AND action = 'inference.credential.selection.changed'
            """)
            .all()
        #expect(audits.count == (assigning ? 0 : 1))
    }

    private static func waitForSelectionLock(on sql: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let blocked = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if blocked != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected selection to wait on the held lock")
    }

    @Test
    func platformOnlyRouteKeepsItsAssignmentWhenTeamCustodyIsUnavailable() async throws {
        let vault = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.selectionFixture(vault, database: app.db)
            let configured = try #require(fixture.service.configuredRoute("registered", for: fixture.group))
            let route = InferenceConnectionService.Route(
                generation: configured.generation,
                revision: configured.revision,
                evidenceSHA256: configured.evidenceSHA256,
                platformCredentialVault: configured.platformCredentialVault
            )
            let service = InferenceConnectionService(
                database: app.db, authorization: fixture.service.authorization, routes: [Data("registered".utf8): route]
            )
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor()) {
                let group = fixture.group
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Assigned")
                let shared = fixture.shared
                let epoch = try #require(try await service.selectCredential(.init(
                    groupID: group,
                    connectionID: connection,
                    expectedSelectionID: nil,
                    selection: .assigned(assignmentID: shared.assignment, versionID: shared.version)
                )))
                let page = InferenceConnectionService.CredentialPage(after: nil, limit: 1)
                let selected = try await service.credentialSelectionState(groupID: group, connectionID: connection, page: page)
                #expect(!selected.supportsTeamOwnedCredential)
                #expect(selected.selectedAssignment?.versionID == shared.version)
                let request = InferenceConnectionService.CredentialSelectionRequest(
                    groupID: group, connectionID: connection, expectedSelectionID: epoch, selection: .teamOwned
                )
                await #expect(throws: InferenceConnectionService.Failure.unavailable) { try await service.selectCredential(request) }
                try await Self.verifySelectionUnchanged(fixture, request: request, assigning: false)
                #expect(vault.starts == 0)
            }
        }
    }

    @Test
    func rotationCannotReserveOrRetryAfterATeamSelectionRoundTrip() async throws {
        let vault = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        let key = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.selectionFixture(vault, database: app.db)
            let service = fixture.service
            let group = fixture.group
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Rotate")
                let prior = try await Self.roundTrip(service, group: group, connection: connection, shared: fixture.shared)
                let target = InferenceConnectionService.CredentialTarget.rotate(connectionID: connection)
                let request = UUID()
                let bytes = Data("synthetic-original".utf8)
                let completed = try await service.writeCredential(
                    groupID: group, target: target, credential: bytes, requestID: request, authentication: key
                )
                try await Self.verifyPendingRotationIsFenced(fixture, vault: vault, key: key, connection: connection, prior: prior)
                let replayed = try await service.writeCredential(
                    groupID: group, target: target, credential: bytes, requestID: request, authentication: key
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                #expect(try encoder.encode(replayed) == encoder.encode(completed))
                #expect(vault.starts == 1)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL locks"), arguments: [false, true])
    func selectionRefreshesTheCapturedTeamRoleAfterWaiting(assigning: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let vault = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
            let fixture = try await Self.selectionFixture(vault, database: app.db)
            let actor = InferenceConnectionServiceTests.actor()
            let authority = GrantorAuthorityProvider { identity in
                #expect(identity == actor.auditContext.actor)
                return .init(issuer: identity.issuer, subject: identity.subject, enabled: true)
            }
            let service = InferenceConnectionService(
                database: app.db, authorization: .init(grantorAuthority: authority), routes: fixture.service.routes
            )
            let assigned = InferenceConnectionService.CredentialSelection.assigned(
                assignmentID: fixture.shared.assignment, versionID: fixture.shared.version
            )
            let connection = try await AuthContext.$current.withValue(actor) {
                try await service.create(groupID: fixture.group, routeID: "registered", label: "Selection")
            }
            let prior = try await AuthContext.$current.withValue(actor) {
                assigning ? nil : try await service.selectCredential(.init(
                    groupID: fixture.group, connectionID: connection, expectedSelectionID: nil, selection: assigned
                ))
            }
            let request = InferenceConnectionService.CredentialSelectionRequest(
                groupID: fixture.group, connectionID: connection, expectedSelectionID: prior, selection: assigning ? assigned : .teamOwned
            )
            let lockedCredential = assigning ? fixture.shared.credential : nil
            // The actor becomes a researcher of the team while the selection waits.
            let member = actor.auditContext.actor
            try await Self.expectRevoked(service, request: request, actor: actor, credential: lockedCredential) { held in
                try await TeamFixtures.changeRole(in: fixture.group, to: .researcher, on: held, of: member.subject, issuer: member.issuer)
            }
            try await Self.verifySelectionUnchanged(fixture, request: request, assigning: assigning)
        }
    }
}
