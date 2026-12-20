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
    @Test(arguments: [false, true])
    func replayRetainedRetirementWithExactCreationAndCommitEvidence(sourceWide: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let live = try await Self.register(.healthKit, on: app)
            let request = try await gates.transaction { transaction, _ in
                try await RecoverySourceRetirement.capture(
                    .init(source: live.source, installation: sourceWide ? nil : live.installation), principal: fixture.principal, on: transaction
                )
            }
            let store = JournalTestStore()
            let digest = try await Self.append(request, sequence: 1, gates: gates, store: store)
            let replay = fixture.replay(gates: gates, store: store)
            try await gates.transition(.fence)
            for cut in [UInt64(0), 0, 1] {
                try await replay.replay(sealedCut: cut, resultDigests: [digest])
            }
            let retained = try await app.grove[SourceInstallationService.self].find(registrationID: live.installation.registrationID)
            #expect((retained.source.revokedAt != nil) == sourceWide)
            #expect((retained.installation.revokedAt != nil) == !sourceWide)
        }
    }

    @Test(arguments: [false, true])
    func replayRejectsRegistrationBoundToAnotherSourceOrOmittedCompetingLogicalSource(omittedSource: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let health = try await Self.register(.healthKit, on: app)
            let sensor = try await Self.register(.sensorKit, on: app)
            let actual = try await Self.request(health, fixture: fixture, gates: gates)
            let wrong = try await Self.request(sensor, fixture: fixture, gates: gates)
            let request = RecoverySourceRetirement(
                participantID: actual.participantID,
                principalID: actual.principalID,
                sourceID: omittedSource ? UUID() : actual.sourceID,
                repositoryKind: actual.repositoryKind,
                keyID: omittedSource ? UUID() : actual.keyID,
                keyEpoch: actual.keyEpoch,
                sourceCreatedAtMicroseconds: actual.sourceCreatedAtMicroseconds,
                installation: omittedSource
                    ? .init(registrationID: UUID(), createdAtMicroseconds: actual.sourceCreatedAtMicroseconds) : wrong.installation
            )
            let store = JournalTestStore()
            let digest = try await Self.append(request, sequence: 1, gates: gates, store: store)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
            }
            let retained = try await app.grove[SourceInstallationService.self].find(registrationID: sensor.installation.registrationID)
            #expect(retained == sensor)
        }
    }

    @Test(arguments: [false, true])
    func retainedRegistrationWithoutCreationAuditIsRejected(sourceWide: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let source = sourceWide ? try await SourceBindingFixture.unprovisioned(on: app.db) : try await Self.register(.healthKit, on: app).source
            let id = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            if !sourceWide {
                let verifier = try Self.credential(id).verifier(participantID: source.participantID, sourceID: source.id, registrationID: id)
                try await sql.raw("""
                    INSERT INTO source_installations (participant_id, source_id, registration_id, credential_verifier, created_at)
                    VALUES (\(bind: source.participantID), \(bind: source.id), \(bind: id), \(bind: RedactedSQLBind(value: verifier)), CURRENT_TIMESTAMP)
                    """)
                    .run()
            }
            let target: RecoverySourceRetirement.Target = sourceWide ? .source(source.id) : .installation(id)
            let request = try await gates.transaction { transaction, _ in
                let state = try await RecoverySourceRetirement.load(target, participant: source.participantID, on: transaction)
                return try await RecoverySourceRetirement.capture(state, principal: fixture.principal, on: transaction)
            }
            await #expect(throws: RecoveryGateError.mismatch) {
                if sourceWide {
                    _ = try await app.grove[SourceBindingService.self].revoke(id: source.id)
                } else {
                    _ = try await app.grove[SourceInstallationService.self].revoke(registrationID: id)
                }
            }
            let store = JournalTestStore()
            let digest = try await Self.append(request, sequence: 1, gates: gates, store: store)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
            }
        }
    }
}
