// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryProviderDisconnectTests {
    private static func rotationWorker(
        on app: Application, prepared: ProviderIngestionFixture.Prepared, authorization: ProviderFixture.Authorization
    ) throws -> ProviderIngestionService {
        try ProviderIngestionFixture.worker(
            on: app,
            prepared: prepared,
            authorization: authorization,
            upstream: .init(measuredAt: Date()),
            validator: ClinicalEventBatchTests.validator()
        )
    }

    private static func rotate(_ worker: ProviderIngestionService, for authority: ProviderWorkerAuthority) async throws -> UUID {
        let id = authority.connectionID
        let before = try await ProviderSQL.connection(id, on: worker.database)
        _ = try await worker.credentialService.credentials(for: authority)
        let sql = try ProviderSQL.sql(worker.database)
        let audits = try await sql.raw("""
            SELECT id FROM audit_events WHERE action = 'provider.credential.rotated' AND target_id = \(bind: id)
                AND target_version = \(bind: String(before.credentialVersion + 1)) AND outcome = 'succeeded'
            """)
            .all(decodingColumn: "id", as: UUID.self)
        try #require(audits.count == 1)
        return audits[0]
    }

    @Test
    func onlyVerifiedFreshAuthorizationSurvivesCheckpointVerification() async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let sql = try ProviderSQL.sql(app.db)
            let original = try await fixture.link(service)
            _ = try await service.disconnect(id: original.connectionID)
            let later = try await fixture.link(service, registrationID: original.registrationID)
            #expect(later.scope == original.scope && later.generation == original.generation + 2 && later.linkAuditID != original.linkAuditID)
            try await Self.lease(later, on: sql)
            let before = try await ProviderSQL.connection(later.connectionID, on: app.db)
            let digest = try await fixture.digest(gates)
            let verified = try await fixture.proof(later, service: service)
            let wrongLink = try await fixture.proof(original, service: service)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates).replay(sealedCut: 1, resultDigests: [digest])
            }
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates, verified: [later.connectionID: wrongLink]).replay(sealedCut: 1, resultDigests: [digest])
            }
            let replay = fixture.replay(gates, verified: [later.connectionID: verified])
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            try await Self.expectState(later, disconnected: false, on: sql)
            let after = try await ProviderSQL.connection(later.connectionID, on: app.db)
            let preserved = before.credentialVersion == after.credentialVersion && before.credentialEnvelope == after.credentialEnvelope
            #expect(preserved)
            try await sql.raw("UPDATE provider_connections SET generation = generation + 1 WHERE id = \(bind: later.connectionID)").run()
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
        }
    }

    @Test(arguments: [false, true])
    func freshLinkCannotRetainAnOlderEnvelope(restoreVersion: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let original = try await fixture.link(service)
            let old = try await ProviderSQL.connection(original.connectionID, on: app.db)
            guard let envelope = old.credentialEnvelope else { throw RecoveryGateError.mismatch }
            _ = try await service.disconnect(id: original.connectionID)
            let fresh = try await fixture.link(service, registrationID: original.registrationID)
            let proof = try await fixture.proof(fresh, service: service)
            let digest = try await fixture.digest(gates)
            try await gates.transition(.fence)
            let sql = try ProviderSQL.sql(app.db)
            let version = restoreVersion ? old.credentialVersion : proof.credentialVersion
            let encoded = try ProviderSQL.encode(envelope)
            try await sql.raw("""
                UPDATE provider_connections SET credential_version = \(bind: version), credential_envelope = \(bind: RedactedSQLBind(value: encoded))
                WHERE id = \(bind: fresh.connectionID)
                """)
                .run()
            let replay = fixture.replay(gates, verified: [fresh.connectionID: proof])
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
            if restoreVersion {
                let stale = try await fixture.proof(fresh, service: service)
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await fixture.replay(gates, verified: [fresh.connectionID: stale]).replay(sealedCut: 1, resultDigests: [digest])
                }
            }
        }
    }

    @Test
    func freshAuthorizationRequiresExactSubsequentRotationEvidence() async throws {
        let fixture = Fixture()
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            try await fixture.withRecovery(app, authorization: authorization) { gates, service in
                _ = try await service.disconnect(id: prepared.connection.id)
                await authorization.setCredentialLifetime(60)
                let link = try await fixture.link(service, registrationID: prepared.connection.registrationID)
                let initial = try await fixture.proof(link, service: service)
                let worker = try Self.rotationWorker(on: app, prepared: prepared, authorization: authorization)
                let dispatch = try #require(try await worker.prepare(connectionID: link.connectionID, sourceToken: "getmeas:1", now: Date()))
                let first = try await Self.rotate(worker, for: dispatch.authority)
                await authorization.setCredentialLifetime(600)
                let second = try await Self.rotate(worker, for: dispatch.authority)
                let sql = try ProviderSQL.sql(app.db)
                let verified = try await fixture.proof(link, service: service, rotations: [first, second])
                #expect(verified.credentialVersion == initial.credentialVersion + 2)
                let digest = try await fixture.digest(gates)
                try await gates.transition(.fence)
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await fixture.replay(gates, verified: [link.connectionID: initial]).replay(sealedCut: 1, resultDigests: [digest])
                }
                let invalid: [[UUID]] = [[], [second], [UUID(), second], [first, first], [second, first], [UUID(), first, second]]
                for ids in invalid {
                    let proof = try await fixture.proof(link, service: service, rotations: ids)
                    let replay = fixture.replay(gates, verified: [link.connectionID: proof])
                    await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
                }
                try await fixture.replay(gates, verified: [link.connectionID: verified]).replay(sealedCut: 1, resultDigests: [digest])
                try await Self.expectState(link, disconnected: false, on: sql)
            }
        }
    }

    @Test(arguments: [false, true])
    func intermediateDisconnectRequiresOneMatchingJournalEntry(unaccounted: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let original = try await fixture.link(service)
            _ = try await service.disconnect(id: original.connectionID)
            let middle = try await fixture.link(service, registrationID: original.registrationID)
            if unaccounted {
                try await app.db.transaction { transaction in
                    let connection = try await ProviderSQL.connection(middle.connectionID, on: transaction)
                    _ = try await ProviderConnectionService.applyDisconnect(
                        connection, context: ClinicalEventStoreTests.participant.auditContext, on: transaction
                    )
                }
            }
            let later = try await fixture.link(service, registrationID: original.registrationID)
            let proof = try await fixture.proof(later, service: service)
            let digest = try await fixture.digest(gates)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates, verified: [later.connectionID: proof])
            if !unaccounted {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
                try await app.db.transaction { transaction in
                    _ = try await AuditRepository.recordMutation(.init(
                        context: ClinicalEventStoreTests.participant.auditContext,
                        action: .providerConnectionDisconnected,
                        scope: .participantProvider(participantID: middle.participantID, registrationID: middle.registrationID),
                        target: .init(id: middle.connectionID, version: String(middle.generation))
                    ), on: transaction)
                }
            }
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
        }
    }
}


extension RecoveryProviderDisconnectTests {
    private static func dispatchIntent(_ id: UUID, link: RecoveryProviderLink, on database: any Database) async throws {
        try await database.transaction { transaction in
            try await ProviderSQL.lockParticipant(link.participantID, on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            try await sql.raw("UPDATE provider_link_intents SET status = 'dispatched' WHERE id = \(bind: id) AND status = 'pending'").run()
            try await AuditRepository.recordMutation(.init(
                context: ClinicalEventStoreTests.participant.auditContext,
                action: .providerLinkDispatched,
                scope: .participantProvider(participantID: link.participantID, registrationID: link.registrationID),
                target: .init(id: id)
            ), on: transaction)
        }
    }

    @Test(arguments: [false, true])
    func restoredObsoleteIntentContradictsExistingReceipt(dispatched: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let sql = try ProviderSQL.sql(app.db)
            let link = try await fixture.link(service)
            let intent = try await service.start(registrationID: link.registrationID, redirectID: "native")
            if dispatched { try await Self.dispatchIntent(intent.id, link: link, on: app.db) }
            guard let verifier = try await sql.raw("SELECT verifier_envelope FROM provider_link_intents WHERE id = \(bind: intent.id)")
                .first(decodingColumn: "verifier_envelope", as: String.self) else { throw RecoveryGateError.mismatch }
            let digest = try await fixture.append(link, gates: gates)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            let status = dispatched ? "dispatched" : "pending"
            try await sql.raw("""
                UPDATE provider_link_intents SET status = \(bind: status), verifier_envelope = \(bind: RedactedSQLBind(value: verifier))
                WHERE id = \(bind: intent.id) AND status = 'uncertain'
                """)
                .run()
            for cut: UInt64 in [0, 1] {
                await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: cut, resultDigests: [digest]) }
            }
            #expect(try await sql.raw("SELECT id FROM provider_link_intents WHERE id = \(bind: intent.id) AND status = \(bind: status)").all().count == 1)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations WHERE sealed").all().count == 1)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'provider.connection.disconnected'").all().count == 1)
        }
    }

    @Test
    func intentWithAmbiguousStartTimeRefusesCheckpoint() async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let link = try await fixture.link(service)
            _ = try await service.disconnect(id: link.connectionID)
            let intent = try await service.start(registrationID: link.registrationID, redirectID: "native")
            let digest = try await fixture.digest(gates)
            try await gates.transition(.fence)
            let sql = try ProviderSQL.sql(app.db)
            try await sql.raw("""
                UPDATE provider_link_intents SET expires_at = (
                    SELECT occurred_at FROM audit_events WHERE action = 'provider.connection.disconnected'
                        AND target_id = \(bind: link.connectionID)
                ) + \(bind: ProviderConnectionService.linkIntentLifetime) * interval '1 second'
                WHERE id = \(bind: intent.id)
                """)
                .run()
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates).replay(sealedCut: 1, resultDigests: [digest])
            }
        }
    }

    @Test(arguments: [false, true])
    func checkpointRetainsOnlyProvenFreshIntents(dispatched: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let sql = try ProviderSQL.sql(app.db)
            let link = try await fixture.link(service)
            _ = try await service.disconnect(id: link.connectionID)
            let intent = try await service.start(registrationID: link.registrationID, redirectID: "native")
            if dispatched { try await Self.dispatchIntent(intent.id, link: link, on: app.db) }
            let digest = try await fixture.digest(gates)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            for _ in 0..<2 {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
            }
            let status = dispatched ? "dispatched" : "pending"
            #expect(try await sql.raw("""
                SELECT id FROM provider_link_intents WHERE id = \(bind: intent.id) AND status = \(bind: status) AND verifier_envelope <> ''
                """)
                .all().count == 1)
            try await sql.raw("""
                UPDATE provider_link_intents SET registration_generation = registration_generation + 1 WHERE id = \(bind: intent.id)
                """)
                .run()
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
        }
    }
}


extension RecoveryProviderDisconnectTests {
    enum Interruption: Sendable, CaseIterable {
        case issuance
        case rotation
        case beforeReconnect
    }

    // Retain the envelope beside the terminal audit to simulate contradictory restored history.
    private static func interrupt(
        _ link: RecoveryProviderLink, action: AuditEvent.Action, worker: ProviderWorkerIdentity, on database: any Database
    ) async throws {
        try await database.transaction { transaction in
            let connection = try await ProviderSQL.connection(link.connectionID, on: transaction)
            let context = try await worker.audit(participantID: link.participantID, on: transaction)
            try await AuditRepository.recordMutation(.init(
                context: context,
                action: action,
                scope: .participantProvider(participantID: link.participantID, registrationID: link.registrationID),
                target: .init(id: link.connectionID, version: String(connection.credentialVersion))
            ), on: transaction)
        }
    }

    @Test(arguments: Interruption.allCases, [AuditEvent.Action.providerCredentialRetired, .providerCredentialUncertain])
    func rotationCannotResumeAfterTerminalAudit(interruption: Interruption, action: AuditEvent.Action) async throws {
        let fixture = Fixture()
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try Self.rotationWorker(on: app, prepared: prepared, authorization: authorization)
            try await fixture.withRecovery(app, authorization: authorization) { gates, service in
                let id = prepared.connection.id
                _ = try await service.disconnect(id: id)
                await authorization.setCredentialLifetime(60)
                var link = try await fixture.link(service, registrationID: prepared.connection.registrationID)
                var rotations: [UUID] = []
                var dispatch = try #require(try await worker.prepare(connectionID: id, sourceToken: "getmeas:1", now: Date()))
                if interruption != .issuance {
                    rotations.append(try await Self.rotate(worker, for: dispatch.authority))
                }
                try await Self.interrupt(link, action: action, worker: worker.worker, on: app.db)
                if interruption == .beforeReconnect {
                    let fresh = try await fixture.link(service, registrationID: link.registrationID)
                    try #require(fresh.connectionID == id && fresh.generation == link.generation + 1)
                    link = fresh
                    rotations = []
                    dispatch = try #require(try await worker.prepare(connectionID: id, sourceToken: "getmeas:1", now: Date()))
                }
                rotations.append(try await Self.rotate(worker, for: dispatch.authority))
                let proof = try await fixture.proof(link, service: service, rotations: rotations)
                let digest = try await fixture.digest(gates)
                try await gates.transition(.fence)
                let replay = fixture.replay(gates, verified: [id: proof])
                if interruption == .beforeReconnect {
                    try await replay.replay(sealedCut: 1, resultDigests: [digest])
                    try await Self.expectState(link, disconnected: false, on: ProviderSQL.sql(app.db))
                } else {
                    await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
                }
            }
        }
    }
}


extension RecoveryProviderDisconnectTests {
    private static func endCredential(
        _ connection: ProviderConnection,
        prepared: ProviderIngestionFixture.Prepared?,
        authorization: ProviderFixture.Authorization,
        on app: Application
    ) async throws {
        if let prepared {
            await authorization.setRefreshFailure()
            let worker = try Self.rotationWorker(on: app, prepared: prepared, authorization: authorization)
            let dispatch = try #require(try await worker.prepare(connectionID: connection.id, sourceToken: "getmeas:1", now: Date()))
            await #expect(throws: ProviderFailure.reauthorizationRequired) {
                try await worker.credentialService.credentials(for: dispatch.authority)
            }
        } else {
            let retirement = ProviderCredentialRetirement(
                database: app.db,
                registrationIDs: [connection.registrationID],
                worker: .init(issuer: "https://example.test/workers", clientID: "provider-worker", applicationRevision: nil),
                retention: 0
            )
            try await retirement.run(now: connection.dormantUntil.addingTimeInterval(1))
        }
        let sql = try ProviderSQL.sql(app.db)
        let action: AuditEvent.Action = prepared == nil ? .providerCredentialRetired : .providerCredentialUncertain
        let rows = try await sql.raw("""
            SELECT a.id FROM audit_events a JOIN provider_connections c ON c.id = a.target_id
            WHERE c.id = \(bind: connection.id) AND c.credential_envelope IS NULL AND c.status = 'reauthorization-required'
                AND a.action = \(bind: action.rawValue) AND a.outcome = 'succeeded' AND a.target_version = \(bind: String(connection.credentialVersion))
            """)
            .all()
        try #require(rows.count == 1)
    }

    private static func restoreEnvelope(_ connection: ProviderConnection, on database: any Database) async throws {
        guard let envelope = connection.credentialEnvelope else { throw RecoveryGateError.mismatch }
        let sql = try ProviderSQL.sql(database)
        let encoded = try ProviderSQL.encode(envelope)
        let rows = try await sql.raw("""
            UPDATE provider_connections SET credential_envelope = \(bind: RedactedSQLBind(value: encoded)),
                status = 'active', refresh_state = 'ready', refresh_id = NULL
            WHERE id = \(bind: connection.id) AND generation = \(bind: connection.generation)
                AND credential_version = \(bind: connection.credentialVersion) RETURNING id
            """)
            .all()
        try #require(rows.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func terminalAuditRequiresFreshAuthorization(failedRefresh: Bool, superseded: Bool) async throws {
        let fixture = Fixture()
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared: ProviderIngestionFixture.Prepared?
            if failedRefresh {
                prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
                await authorization.setCredentialLifetime(60)
            } else {
                try await ParticipantFixtures.createParticipant(on: app.db)
                prepared = nil
            }
            try await fixture.withRecovery(app, authorization: authorization) { gates, service in
                let id: UUID
                if let prepared {
                    id = prepared.connection.id
                } else {
                    id = try await fixture.link(service).connectionID
                }
                let disconnected = try await service.disconnect(id: id)
                let link = try await fixture.link(service, registrationID: disconnected.registrationID)
                let before = try await ProviderSQL.connection(id, on: app.db)
                let proof = try await fixture.proof(link, service: service)
                try await Self.endCredential(before, prepared: prepared, authorization: authorization, on: app)
                let digest = try await fixture.digest(gates)
                if superseded {
                    let fresh = try await fixture.link(service, registrationID: link.registrationID)
                    let verified = try await fixture.proof(fresh, service: service)
                    #expect(fresh.connectionID == id && verified.credentialVersion == proof.credentialVersion + 1)
                    try await gates.transition(.fence)
                    try await fixture.replay(gates, verified: [id: verified]).replay(sealedCut: 1, resultDigests: [digest])
                } else {
                    try await gates.transition(.fence)
                    try await Self.restoreEnvelope(before, on: app.db)
                    let replay = fixture.replay(gates, verified: [id: proof])
                    await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: [digest]) }
                }
            }
        }
    }
}
