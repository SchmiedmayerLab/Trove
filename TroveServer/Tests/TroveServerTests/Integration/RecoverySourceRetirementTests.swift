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
struct RecoverySourceRetirementTests {
    struct Fixture: Sendable {
        let scope = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let principal = UUID()

        func withApp(
            createParticipant: Bool = true, _ body: @escaping @Sendable (Application, RecoveryGateRepository) async throws -> Void
        ) async throws {
            try await TestApp.withApp(
                token: .none,
                repeatableReadDefault: true,
                membershipRecovery: { app in
                    try .active(RecoveryMembershipRuntime(
                        gates: scope.repository(for: app),
                        store: store,
                        epochStarts: [.init(epoch: 1, firstSequence: 1)],
                        principal: { actor, _ in
                            guard actor == ClinicalEventStoreTests.participant.auditContext.actor else { throw RecoveryGateError.mismatch }
                            return principal
                        }
                    ))
                }
            ) { app, _ in
                let gates = try scope.repository(for: app)
                try await gates.transition(.bootstrap)
                try await gates.transition(.activate)
                if createParticipant { try await ParticipantFixtures.createParticipant(on: app.db) }
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await body(app, gates)
                }
            }
        }

        func replay(gates: RecoveryGateRepository, store: any RecoveryJournalStore) -> RecoveryMembershipReplay {
            .init(gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)], principal: { actor, _ in
                guard actor == ClinicalEventStoreTests.participant.auditContext.actor else { throw RecoveryGateError.mismatch }
                return principal
            })
        }
    }

    static func credential(_ id: UUID) throws -> SourceInstallationCredential {
        try .init(base64: SourceBindingFixture.credentialBase64(id))
    }

    static func register(
        _ kind: SourceRepositoryKind, on app: Application, id: UUID = UUID()
    ) async throws -> SourceInstallationService.Registration {
        try await app.grove[SourceInstallationService.self].register(registrationID: id, repositoryKind: kind, credential: credential(id))
    }

    static func recover(_ registration: SourceInstallationService.Registration, on app: Application) async throws {
        let id = registration.installation.registrationID
        _ = try await app.grove[SourceInstallationService.self].recover(registrationID: id, credential: credential(id))
    }

    static func retire(_ registration: SourceInstallationService.Registration, sourceWide: Bool, on app: Application) async throws -> Bool {
        if sourceWide {
            return try await app.grove[SourceBindingService.self].revoke(id: registration.source.id).changed
        }
        return try await app.grove[SourceInstallationService.self].revoke(registrationID: registration.installation.registrationID).changed
    }

    static func checkBlocked(_ registration: SourceInstallationService.Registration, on app: Application) async {
        await #expect(throws: (any Error).self) { try await recover(registration, on: app) }
    }

    @Test(arguments: [false, true], [false, true])
    func pendingRestrictionFencesOnlyItsDependenciesAndSeals(committed: Bool, sourceWide: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let first = try await Self.register(.healthKit, on: app)
            let sibling = try await Self.register(.healthKit, on: app)
            let sensor = try await Self.register(.sensorKit, on: app)
            await fixture.store.refuse(committed ? "results" : "reservations")
            await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await Self.retire(first, sourceWide: sourceWide, on: app) }
            let scope: RecoveryScopeID = sourceWide ? .source(participant: first.source.participantID, source: first.source.id)
                : .installation(participant: first.source.participantID, source: first.source.id, registration: first.installation.registrationID)
            let pending = try #require(try await gates.pendingSourceRetirement(scope))
            #expect((pending.outbox != nil) == committed)
            await Self.checkBlocked(first, on: app)
            try await Self.recover(sensor, on: app)
            if sourceWide {
                await Self.checkBlocked(sibling, on: app)
            } else {
                try await Self.recover(sibling, on: app)
                _ = try await Self.register(.healthKit, on: app)
            }
            await fixture.store.refuse(nil)
            #expect(try await Self.retire(first, sourceWide: sourceWide, on: app))
            #expect(try await !Self.retire(first, sourceWide: sourceWide, on: app))
            #expect(try await gates.pendingSourceRetirement(scope) == nil)
            let record = try await gates.record(pending.operation.id)
            let result = try #require(record.outbox)
            let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
            try await gates.transition(.fence)
            try await fixture.replay(gates: gates, store: fixture.store).replay(sealedCut: 1, resultDigests: [digest])
        }
    }

    @Test
    func pendingInstallationBlocksNativeEventAdmissionButSiblingCanDeliver() async throws {
        let fixture = Fixture()
        try await fixture.withApp(createParticipant: false) { app, _ in
            let data = try await ClinicalEventStoreTests.prepare(on: app)
            let sibling = try await Self.register(.healthKit, on: app)
            #expect(sibling.source.id == data.source.id)
            let events = ClinicalEventStore(database: app.db)
            _ = try await events.accept(
                ClinicalEventStoreTests.event(source: data.source),
                sourceID: data.source.id,
                targets: data.targets,
                installation: data.installation
            )
            await fixture.store.refuse("reservations")
            await #expect(throws: RecoveryJournalError.writeUnconfirmed) {
                try await app.grove[SourceInstallationService.self].revoke(registrationID: data.installationID)
            }
            let next = try ClinicalEventStoreTests.event(source: data.source, sequence: 2)
            await #expect(throws: RecoveryGateError.pending) {
                try await events.accept(next, sourceID: data.source.id, targets: data.targets, installation: data.installation)
            }
            _ = try await events.accept(
                next, sourceID: data.source.id, targets: data.targets, installation: SourceBindingFixture.proof(sibling.installation.registrationID)
            )
            try await ClinicalEventStoreTests.expectRows(events: 2, nodes: 4, facts: 2, grants: 4, on: app.db)
        }
    }

    @Test
    func failedRevocationAuditRollsBackAndRetainedReceiptSeals() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let registration = try await Self.register(.healthKit, on: app)
            try await TaskCompletionFixture.failAudit(.sourceRevoked, on: app)
            await #expect(throws: (any Error).self) { try await Self.retire(registration, sourceWide: true, on: app) }
            let state = try await app.grove[SourceBindingService.self].find(id: registration.source.id)
            #expect(state.revokedAt == nil)
            let pending = try #require(try await gates.pendingSourceRetirement(
                .source(participant: state.participantID, source: state.id)
            ))
            #expect(pending.outbox == nil)
            try await (try #require(app.db as? any SQLDatabase)).raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            #expect(try await Self.retire(registration, sourceWide: true, on: app))
            #expect(try await gates.record(pending.operation.id).sealed)
        }
    }
}
