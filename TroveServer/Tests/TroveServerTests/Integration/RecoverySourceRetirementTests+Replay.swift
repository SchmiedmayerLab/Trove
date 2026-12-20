// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoverySourceRetirementTests {
    static func append(
        _ request: RecoverySourceRetirement, sequence: UInt64, gates: RecoveryGateRepository, store: JournalTestStore
    ) async throws -> Data {
        let reservation = try RecoveryJournalReservation(
            binding: gates.writer, sequence: sequence, operationID: UUID(), scopes: request.scopes, operation: .sourceRetirement(request)
        )
        let effect = RecoverySourceRetirementEffect(
            effectiveAtMicroseconds: (request.installation?.createdAtMicroseconds ?? request.sourceCreatedAtMicroseconds) + 1, auditID: UUID()
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .sourceRetired(effect))
        try await store.inject(key: gates.writer.prefix + "reservations/\(sequence)", record: reservation)
        try await store.inject(key: gates.writer.prefix + "results/\(sequence)", record: result)
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
    }

    static func request(
        _ registration: SourceInstallationService.Registration, fixture: Fixture, gates: RecoveryGateRepository
    ) async throws -> RecoverySourceRetirement {
        try await gates.transaction { transaction, _ in
            try await RecoverySourceRetirement.capture(
                .init(source: registration.source, installation: registration.installation), principal: fixture.principal, on: transaction
            )
        }
    }

    private static func omittedInstallation(_ request: RecoverySourceRetirement, id: UUID) -> RecoverySourceRetirement {
        .init(
            participantID: request.participantID,
            principalID: request.principalID,
            sourceID: request.sourceID,
            repositoryKind: request.repositoryKind,
            keyID: request.keyID,
            keyEpoch: request.keyEpoch,
            sourceCreatedAtMicroseconds: request.sourceCreatedAtMicroseconds,
            installation: .init(registrationID: id, createdAtMicroseconds: request.sourceCreatedAtMicroseconds + 1)
        )
    }

    private static func omittedSource(_ request: RecoverySourceRetirement) -> RecoverySourceRetirement {
        .init(
            participantID: request.participantID,
            principalID: request.principalID,
            sourceID: UUID(),
            repositoryKind: .sensorKit,
            keyID: UUID(),
            keyEpoch: request.keyEpoch,
            sourceCreatedAtMicroseconds: request.sourceCreatedAtMicroseconds,
            installation: nil
        )
    }

    private static func checkInsertionGuard(
        _ request: RecoverySourceRetirement, live: SourceInstallationService.Registration, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let verifier = try credential(request.targetID).verifier(
            participantID: request.participantID, sourceID: live.source.id, registrationID: request.targetID
        )
        await #expect {
            try await sql.raw("""
                INSERT INTO source_installations(participant_id, source_id, registration_id, credential_verifier, created_at)
                VALUES (\(bind: request.participantID), \(bind: live.source.id), \(bind: request.targetID), \(bind: RedactedSQLBind(value: verifier)), now())
                """)
                .run()
        } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
    }

    private static func checkLogicalSourceGuard(_ request: RecoverySourceRetirement, live: SourceBinding, on app: Application) async throws {
        let id = UUID(), key = UUID()
        let root = ClinicalEventStoreTests.participant.issuer + "/trove/sources/" + id.uuidString.lowercased()
        let system = try SourceIdentityNamespaces.assign(root: root, keyID: key).recordVersion.rawValue
        let sql = try #require(app.db as? any SQLDatabase)
        await #expect {
            try await sql.raw("""
                INSERT INTO source_bindings (id, participant_id, key_id, key_epoch, repository_kind, kind, identifier_root,
                   event_identifier_system, participant_identifier_system, participant_identifier_value, created_at)
                VALUES (\(bind: id), \(bind: request.participantID), \(bind: key), '1', \(bind: request.repositoryKind.rawValue),
                    'participant-app', \(bind: root), \(bind: system), \(bind: live.participantIdentifierSystem),
                    \(bind: live.participantIdentifierValue), now())
                """)
                .run()
        } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
    }

    @Test
    func replayRetainsOmittedIncarnationsAndPreservesSiblingAuthority() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let live = try await Self.register(.healthKit, on: app)
            let actual = try await Self.request(live, fixture: fixture, gates: gates)
            let installation = Self.omittedInstallation(actual, id: UUID())
            let source = Self.omittedSource(actual)
            let store = JournalTestStore()
            let digests = [
                try await Self.append(installation, sequence: 1, gates: gates, store: store),
                try await Self.append(source, sequence: 2, gates: gates, store: store)
            ]
            let replay = fixture.replay(gates: gates, store: store)
            try await gates.transition(.fence)
            for cut in [UInt64(0), 0, 2] {
                try await replay.replay(sealedCut: cut, resultDigests: digests)
                let sql = try #require(app.db as? any SQLDatabase)
                #expect(try await RecoverySourceRetirement.hasInstallationMarker(installation.targetID, participant: actual.participantID, on: sql))
                #expect(try await RecoverySourceRetirement.hasSourceMarker(source.sourceID, on: sql))
            }
            try await gates.transition(.activate)
            await #expect(throws: ServerError.self) { try await Self.register(.healthKit, on: app, id: installation.targetID) }
            await #expect(throws: ServerError.self) { try await Self.register(.sensorKit, on: app) }
            try await Self.recover(live, on: app)
            let fresh = try await Self.register(.healthKit, on: app)
            #expect(fresh.source.id == live.source.id)
            try await Self.checkInsertionGuard(installation, live: live, on: app)
            try await Self.checkLogicalSourceGuard(source, live: live.source, on: app)
        }
    }

    @Test
    func replayRejectsStalePrincipalAndSourceIncarnation() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let live = try await Self.register(.healthKit, on: app)
            let actual = try await Self.request(live, fixture: fixture, gates: gates)
            let invalid = [
                RecoverySourceRetirement(
                    participantID: actual.participantID,
                    principalID: UUID(),
                    sourceID: actual.sourceID,
                    repositoryKind: actual.repositoryKind,
                    keyID: actual.keyID,
                    keyEpoch: actual.keyEpoch,
                    sourceCreatedAtMicroseconds: actual.sourceCreatedAtMicroseconds,
                    installation: actual.installation
                ),
                RecoverySourceRetirement(
                    participantID: actual.participantID,
                    principalID: actual.principalID,
                    sourceID: actual.sourceID,
                    repositoryKind: actual.repositoryKind,
                    keyID: UUID(),
                    keyEpoch: actual.keyEpoch,
                    sourceCreatedAtMicroseconds: actual.sourceCreatedAtMicroseconds,
                    installation: actual.installation
                )
            ]
            try await gates.transition(.fence)
            for request in invalid {
                let store = JournalTestStore()
                let digest = try await Self.append(request, sequence: 1, gates: gates, store: store)
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await fixture.replay(gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
                }
            }
            let retained = try await app.grove[SourceInstallationService.self].find(registrationID: live.installation.registrationID)
            #expect(retained == live)
        }
    }

    @Test(arguments: [false, true])
    func orderedSourceRetirementRejectsLaterInstallationBirth(contradictory: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let live = try await Self.register(.healthKit, on: app)
            let actual = try await Self.request(live, fixture: fixture, gates: gates)
            let omitted = Self.omittedSource(actual)
            let registration = RecoverySourceRetirement(
                participantID: omitted.participantID,
                principalID: omitted.principalID,
                sourceID: omitted.sourceID,
                repositoryKind: omitted.repositoryKind,
                keyID: omitted.keyID,
                keyEpoch: omitted.keyEpoch,
                sourceCreatedAtMicroseconds: omitted.sourceCreatedAtMicroseconds,
                installation: .init(registrationID: UUID(), createdAtMicroseconds: omitted.sourceCreatedAtMicroseconds + (contradictory ? 2 : 1))
            )
            let store = JournalTestStore()
            let digests = [
                try await Self.append(omitted, sequence: 1, gates: gates, store: store),
                try await Self.append(registration, sequence: 2, gates: gates, store: store)
            ]
            try await gates.transition(.fence)
            let replay = fixture.replay(gates: gates, store: store)
            if contradictory {
                await #expect(throws: RecoveryJournalError.invalidRecord) {
                    try await replay.replay(sealedCut: 0, resultDigests: digests)
                }
            } else {
                try await replay.replay(sealedCut: 0, resultDigests: digests)
                try await replay.replay(sealedCut: 2, resultDigests: digests)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await RecoverySourceRetirement.hasSourceMarker(omitted.sourceID, on: sql) == !contradictory)
        }
    }

    @Test(arguments: [false, true])
    func replayRefusesSurvivingOmittedRegistrationCreation(matches: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates in
            let health = try await Self.register(.healthKit, on: app)
            let sensor = try await Self.register(.sensorKit, on: app)
            let request = try await Self.request(health, fixture: fixture, gates: gates)
            let omitted = Self.omittedInstallation(request, id: UUID())
            try await gates.transaction { transaction, _ in
                try await AuditRepository.recordMutation(.init(
                    context: ClinicalEventStoreTests.participant.auditContext,
                    action: .sourceInstallationRegistered,
                    scope: .participantSource(
                        participantID: sensor.source.participantID, sourceBindingID: matches ? health.source.id : sensor.source.id
                    ),
                    target: .init(id: omitted.targetID)
                ), on: transaction)
            }
            let store = JournalTestStore()
            let digest = try await Self.append(omitted, sequence: 1, gates: gates, store: store)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await fixture.replay(gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await !RecoverySourceRetirement.hasInstallationMarker(omitted.targetID, participant: request.participantID, on: sql))
        }
    }
}
