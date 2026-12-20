// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryProviderDisconnectTests {
    struct Fixture: Sendable {
        let principal = UUID()
        let store = RecoveryMembershipServiceTests.Store()
        let epochs = [RecoveryJournal.EpochStart(epoch: 1, firstSequence: 1)]

        var resolve: RecoveryMembershipRuntime.PrincipalResolver {
            { actor, _ in
                guard actor == ClinicalEventStoreTests.participant.auditContext.actor else { throw RecoveryGateError.mismatch }
                return principal
            }
        }

        func run(_ body: @escaping @Sendable (Application, RecoveryGateRepository, ProviderConnectionService) async throws -> Void) async throws {
            try await TestApp.withApp { app, _ in
                try await ParticipantFixtures.createParticipant(on: app.db)
                try await withRecovery(app, authorization: ProviderFixture.Authorization()) { gates, service in
                    try await body(app, gates, service)
                }
            }
        }

        func withRecovery(
            _ app: Application,
            authorization: ProviderFixture.Authorization,
            body: @Sendable (RecoveryGateRepository, ProviderConnectionService) async throws -> Void
        ) async throws {
            let gates = try RecoveryGateTests.Fixture().repository(for: app)
            let runtime = try RecoveryMembershipRuntime(gates: gates, store: store, epochStarts: epochs, principal: resolve)
            let provider = try ProviderFixture.service(on: app, authorization: authorization)
            let service = try ProviderConnectionService(
                database: app.db,
                vault: provider.vault,
                sourceKeyring: provider.sourceKeyring,
                authorization: provider.authorization,
                recovery: .active(runtime)
            )
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await body(gates, service)
            }
        }

        func link(_ service: ProviderConnectionService, registrationID: UUID? = nil) async throws -> RecoveryProviderLink {
            let id: UUID
            if let registrationID {
                id = registrationID
            } else {
                let registration = try ProviderFixture.registration()
                try await ProviderRegistrationStore(database: service.database).configure(
                    registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
                )
                id = registration.id
            }
            let intent = try await service.start(registrationID: id, redirectID: "native")
            let status = try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: UUID().uuidString)
            let connection = try await ProviderSQL.connection(status.id, on: service.database)
            return try await RecoveryProviderLink.capture(
                connection, owner: ClinicalEventStoreTests.participant.auditContext.actor, principalID: principal, on: service.database
            )
        }

        func proof(
            _ link: RecoveryProviderLink, service: ProviderConnectionService, rotations: [UUID] = []
        ) async throws -> RecoveryProviderLink.VerifiedAuthorization {
            let connection = try await ProviderSQL.connection(link.connectionID, on: service.database)
            guard let envelope = connection.credentialEnvelope else { throw RecoveryGateError.mismatch }
            return try .init(
                link: link,
                credentialVersion: connection.credentialVersion,
                envelope: envelope,
                vault: service.vault,
                rotationAuditIDs: rotations
            )
        }

        func digest(_ gates: RecoveryGateRepository) async throws -> Data {
            let result = try #require(try await store.read(key: gates.writer.prefix + "results/1"))
            return RecoveryJournalEncoding.digest(result)
        }

        func replay(_ gates: RecoveryGateRepository, verified: [UUID: RecoveryProviderLink.VerifiedAuthorization] = [:]) -> RecoveryMembershipReplay {
            .init(gates: gates, store: store, epochStarts: epochs, principal: resolve, verifiedProviderLinks: verified)
        }

        func append(_ link: RecoveryProviderLink, gates: RecoveryGateRepository, sequence: UInt64 = 1) async throws -> Data {
            let reservation = try RecoveryJournalReservation(
                binding: gates.writer, sequence: sequence, operationID: UUID(), scopes: link.scopes, operation: .providerDisconnect(link)
            )
            let effect = RecoveryProviderDisconnectEffect(
                resultingGeneration: link.generation + 1, state: .disconnected, effectiveAtMicroseconds: 1_800_000_000_000_000, auditID: UUID()
            )
            let result = try RecoveryJournalResult(reservation: reservation, outcome: .providerDisconnected(effect))
            try await store.inner.inject(key: gates.writer.prefix + "reservations/\(sequence)", record: reservation)
            try await store.inner.inject(key: gates.writer.prefix + "results/\(sequence)", record: result)
            return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
        }
    }

    static func lease(_ link: RecoveryProviderLink, on sql: any SQLDatabase) async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let demand = try ProviderDemand(consentID: UUID(), profile: "body-weight", start: start, end: start.addingTimeInterval(600))
        let store = try await ProviderCheckpointStore(connectionID: link.connectionID, sourceToken: "getmeas:1", sql: sql)
        let checkpoint = try #require(try await store.next(demands: [demand], purpose: .ordinary, now: Date()))
        let row = try #require(try await sql.raw("""
            UPDATE provider_checkpoints SET generation = generation + 1, status = 'fetching', lease_id = \(bind: UUID()),
                lease_until = now() + interval '1 minute' WHERE id = \(bind: checkpoint.id) RETURNING *
            """)
            .first())
        let leased = try ProviderCheckpoint(row: row)
        #expect(leased.status == .fetching && leased.leaseID != nil)
    }

    static func expectState(_ link: RecoveryProviderLink, disconnected: Bool, on sql: any SQLDatabase) async throws {
        let generation = link.generation + (disconnected ? 1 : 0)
        let rows = try await sql.raw("""
            SELECT c.id FROM provider_connections c JOIN provider_checkpoints p ON p.connection_id = c.id
            WHERE c.id = \(bind: link.connectionID) AND c.generation = \(bind: generation) AND c.source_id = \(bind: link.sourceID)
                AND c.refresh_state = 'ready' AND c.refresh_id IS NULL
                AND c.status = \(bind: disconnected ? "disconnected" : "active") AND (c.credential_envelope IS NULL) = \(bind: disconnected)
                AND p.status = \(bind: disconnected ? "blocked" : "fetching")
                AND (p.lease_id IS NULL) = \(bind: disconnected) AND (p.lease_until IS NULL) = \(bind: disconnected)
            """)
            .all()
        #expect(rows.count == 1)
        let events = try await sql.raw("""
            SELECT id FROM audit_events WHERE target_id = \(bind: link.connectionID) AND action = 'provider.connection.disconnected'
                AND target_version = \(bind: String(link.generation + 1))
            """)
            .all()
        #expect(events.count == (disconnected ? 1 : 0))
    }

    @Test
    func auditRollbackAndUnsealedRetryPreserveOneDecision() async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let sql = try ProviderSQL.sql(app.db)
            let link = try await fixture.link(service)
            let id = link.connectionID
            try await Self.lease(link, on: sql)
            let inactive = try ProviderFixture.service(on: app, authorization: ProviderFixture.Authorization())
            await #expect(throws: RecoveryGateError.inactive) { try await inactive.disconnect(id: id) }
            try await TaskCompletionFixture.failAudit(.providerConnectionDisconnected, on: app)
            await #expect(throws: (any Error).self) { try await service.disconnect(id: id) }
            let pending = try #require(try await gates.pendingProviderDisconnect(id))
            #expect(pending.operation.request == .providerDisconnect(link))
            #expect(pending.operation.scopes.journal == link.scopes)
            #expect(pending.outbox == nil)
            try await Self.expectState(link, disconnected: false, on: sql)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            await fixture.store.refuse("results")
            await #expect(throws: (any Error).self) { try await service.disconnect(id: id) }
            let committed = try await gates.record(pending.operation.id)
            guard case .providerDisconnected(let effect) = committed.outbox?.outcome else { throw RecoveryGateError.mismatch }
            #expect(!committed.sealed && effect.resultingGeneration == link.generation + 1 && effect.state == .disconnected)
            try await Self.expectState(link, disconnected: true, on: sql)
            await fixture.store.refuse(nil)
            for _ in 0..<2 {
                let status = try await service.disconnect(id: id)
                #expect(status.state == .disconnected && status.generation == effect.resultingGeneration)
            }
            let sealed = try await gates.record(pending.operation.id)
            #expect(sealed.sealed && sealed.outbox == committed.outbox)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: effect.auditID)").all().count == 1)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().count == 1)
            try await Self.expectState(link, disconnected: true, on: sql)
        }
    }

    @Test
    func preDisconnectReplayIsAtomicAndIdempotentWithSharedSource() async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let sql = try ProviderSQL.sql(app.db)
            let link = try await fixture.link(service)
            let sibling = try await fixture.link(service)
            #expect(link.sourceID == sibling.sourceID && link.connectionID != sibling.connectionID)
            try await Self.lease(link, on: sql)
            try await Self.lease(sibling, on: sql)
            let obsolete = try await service.start(registrationID: link.registrationID, redirectID: "native")
            let other = try await service.start(registrationID: sibling.registrationID, redirectID: "native")
            let digest = try await fixture.append(link, gates: gates)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await TaskCompletionFixture.failAudit(.providerConnectionDisconnected, on: app)
            await #expect(throws: (any Error).self) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await Self.expectState(link, disconnected: false, on: sql)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM provider_link_intents WHERE id = \(bind: obsolete.id) AND status = 'pending'").all().count == 1)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            for cut: UInt64 in [0, 0, 1] {
                try await replay.replay(sealedCut: cut, resultDigests: [digest])
                try await Self.expectState(link, disconnected: true, on: sql)
                try await Self.expectState(sibling, disconnected: false, on: sql)
                #expect(try await sql.raw("""
                    SELECT id FROM provider_link_intents WHERE id = \(bind: obsolete.id) AND status = 'uncertain' AND verifier_envelope = ''
                    """)
                    .all().count == 1)
                #expect(try await sql.raw("SELECT id FROM provider_link_intents WHERE id = \(bind: other.id) AND status = 'pending'").all().count == 1)
            }
            try await sql.raw("UPDATE provider_checkpoints SET lease_id = \(bind: UUID()) WHERE connection_id = \(bind: link.connectionID)").run()
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
        }
    }
}


extension RecoveryProviderDisconnectTests {
    @Test
    func ambiguousLinkAuditRefusesReplayBeforeAnyMutation() async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let link = try await fixture.link(service)
            let sql = try ProviderSQL.sql(app.db)
            try await Self.lease(link, on: sql)
            let digest = try await fixture.append(link, gates: gates)
            try await app.db.transaction { transaction in
                _ = try await AuditRepository.recordMutation(.init(
                    context: ClinicalEventStoreTests.participant.auditContext,
                    action: .providerLinkCompleted,
                    scope: .participantProvider(participantID: link.participantID, registrationID: link.registrationID),
                    target: .init(id: link.connectionID, version: String(link.generation))
                ), on: transaction)
            }
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates).replay(sealedCut: 0, resultDigests: [digest])
            }
            try await Self.expectState(link, disconnected: false, on: sql)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func matchingUUIDAndGenerationRequireExactPrincipalAndLinkAudit(wrongPrincipal: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let link = try await fixture.link(service)
            let sql = try ProviderSQL.sql(app.db)
            try await Self.lease(link, on: sql)
            let conflicting = RecoveryProviderLink(
                connectionID: link.connectionID,
                participantID: link.participantID,
                registrationID: link.registrationID,
                sourceID: link.sourceID,
                principalID: wrongPrincipal ? UUID() : link.principalID,
                generation: link.generation,
                linkAuditID: wrongPrincipal ? link.linkAuditID : UUID()
            )
            let digest = try await fixture.append(conflicting, gates: gates)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates).replay(sealedCut: 0, resultDigests: [digest])
            }
            try await Self.expectState(link, disconnected: false, on: sql)
        }
    }

    @Test
    func repeatedDisconnectHistoryCannotRetireTheSameGenerationTwice() async throws {
        let fixture = Fixture()
        try await fixture.run { _, gates, service in
            let link = try await fixture.link(service)
            let first = try await fixture.append(link, gates: gates)
            let duplicate = try await fixture.append(link, gates: gates, sequence: 2)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await fixture.replay(gates).replay(sealedCut: 0, resultDigests: [first, duplicate])
            }
        }
    }
}


extension RecoveryProviderDisconnectTests {
    private struct InterceptedExchange: ProviderAuthorizationClient {
        let base: any ProviderAuthorizationClient
        let beforeReturn: @Sendable () async throws -> Void

        func exchange(registration: ProviderRegistration, code: String, redirect: URL, verifier: String?) async throws -> ProviderCredentials {
            let credentials = try await base.exchange(registration: registration, code: code, redirect: redirect, verifier: verifier)
            try await beforeReturn()
            return credentials
        }

        func refresh(registration: ProviderRegistration, credentials: ProviderCredentials) async throws -> ProviderCredentials {
            throw ProviderFailure.unavailable
        }
    }

    @Test
    func disconnectCancelsNativeAcquisitionLease() async throws {
        let fixture = Fixture()
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let id = prepared.connection.id
            let dispatch = try #require(try await worker.prepare(connectionID: id, sourceToken: "getmeas:1", now: Date()))
            let sql = try ProviderSQL.sql(app.db)
            let checkpointID = dispatch.authority.checkpointID
            let query: SQLQueryString = "SELECT * FROM provider_checkpoints WHERE id = \(bind: checkpointID)"
            let before = try ProviderCheckpoint(row: #require(try await sql.raw(query).first()))
            #expect(before.status == .fetching && before.leaseID == dispatch.authority.leaseID && before.leaseUntil != nil)
            try await fixture.withRecovery(app, authorization: authorization) { _, service in
                _ = try await service.disconnect(id: id)
            }
            let after = try ProviderCheckpoint(row: #require(try await sql.raw(query).first()))
            #expect(after.status == .blocked && after.leaseID == nil && after.leaseUntil == nil)
            #expect(after.generation == before.generation && after.window == before.window)
            #expect(try after.coverage.digest == before.coverage.digest)
        }
    }

    @Test(arguments: ["reservations", "results"])
    func pendingDisconnectFencesOnlyTheAffectedLinkIntents(refused: String) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let original = try await fixture.link(service)
            let sibling = try await fixture.link(service)
            let old = try await service.start(registrationID: original.registrationID, redirectID: "native")
            let other = try await service.start(registrationID: sibling.registrationID, redirectID: "native")
            await fixture.store.refuse(refused)
            await #expect(throws: (any Error).self) { try await service.disconnect(id: original.connectionID) }
            let pending = try #require(try await gates.pendingProviderDisconnect(original.connectionID))
            #expect((pending.outbox != nil) == (refused == "results"))
            await #expect(throws: ProviderFailure.fenced) {
                try await service.complete(id: old.id, state: ProviderFixture.state(old), code: UUID().uuidString)
            }
            await #expect(throws: ProviderFailure.fenced) {
                try await service.start(registrationID: original.registrationID, redirectID: "native")
            }
            let unaffected = try await service.complete(id: other.id, state: ProviderFixture.state(other), code: UUID().uuidString)
            #expect(unaffected.id == sibling.connectionID && unaffected.state == .active)
            await fixture.store.refuse(nil)
            let disconnected = try await service.disconnect(id: original.connectionID)
            #expect(disconnected.state == .disconnected)
            #expect(try await gates.record(pending.operation.id).sealed)
            await #expect(throws: ProviderFailure.reauthorizationRequired) {
                try await service.complete(id: old.id, state: ProviderFixture.state(old), code: UUID().uuidString)
            }
            let after = try await ProviderSQL.connection(original.connectionID, on: app.db)
            #expect(after.status == .disconnected && after.generation == disconnected.generation)
            let fresh = try await fixture.link(service, registrationID: original.registrationID)
            #expect(fresh.scope == original.scope && fresh.generation == disconnected.generation + 1)
        }
    }

    @Test(arguments: [false, true])
    func dispatchedExchangeCannotCommitAcrossDisconnect(sealBeforeReturn: Bool) async throws {
        let fixture = Fixture()
        try await fixture.run { app, gates, service in
            let original = try await fixture.link(service)
            let intent = try await service.start(registrationID: original.registrationID, redirectID: "native")
            let exchange = InterceptedExchange(base: service.authorization) {
                if sealBeforeReturn {
                    _ = try await service.disconnect(id: original.connectionID)
                } else {
                    await fixture.store.refuse("reservations")
                    await #expect(throws: (any Error).self) { try await service.disconnect(id: original.connectionID) }
                    #expect(try await gates.pendingProviderDisconnect(original.connectionID) != nil)
                }
            }
            let competing = try ProviderConnectionService(
                database: app.db, vault: service.vault, sourceKeyring: service.sourceKeyring, authorization: exchange, recovery: service.recovery
            )
            await #expect(throws: ProviderFailure.fenced) {
                try await competing.complete(id: intent.id, state: ProviderFixture.state(intent), code: UUID().uuidString)
            }
            if !sealBeforeReturn {
                await fixture.store.refuse(nil)
                _ = try await service.disconnect(id: original.connectionID)
            }
            let sql = try ProviderSQL.sql(app.db)
            #expect(try await sql.raw("""
                SELECT id FROM provider_link_intents WHERE id = \(bind: intent.id) AND status = 'uncertain'
                    AND verifier_envelope = '' AND connection_id IS NULL
                """)
                .all().count == 1)
            let after = try await ProviderSQL.connection(original.connectionID, on: app.db)
            #expect(after.status == .disconnected && after.generation == original.generation + 1)
        }
    }
}
