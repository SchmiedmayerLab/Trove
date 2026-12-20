// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryGateTests {
    private struct ArtifactOwner: Sendable {
        let participant = UUID()
        let source = UUID()
        let artifact = UUID()
        let siblingArtifact = UUID()
        let siblingSource = UUID()

        var participantKey: RecoveryScopeID { .participant(participant) }
        var sourceKey: RecoveryScopeID { .source(participant: participant, source: source) }
        var siblingSourceKey: RecoveryScopeID { .source(participant: participant, source: siblingSource) }
        var artifactKey: RecoveryScopeID { .sourceArtifact(participant: participant, source: source, artifact: artifact) }
        var siblingArtifactKey: RecoveryScopeID { .sourceArtifact(participant: participant, source: source, artifact: siblingArtifact) }

        func installation(_ registration: UUID) -> RecoveryScopeID {
            .installation(participant: participant, source: source, registration: registration)
        }

        func install(on database: any Database, registration: UUID) async throws {
            try await ParticipantFixtures.createParticipant(on: database, identityProviderId: participant.uuidString, id: participant)
            let sql = try #require(database as? any SQLDatabase)
            try await insertSource(source, repository: "healthkit", on: sql)
            try await insertSource(siblingSource, repository: "sensorkit", on: sql)
            try await sql.raw("""
                INSERT INTO public.source_installations (participant_id, source_id, registration_id, credential_verifier, created_at)
                VALUES (\(bind: participant), \(bind: source), \(bind: registration), \(bind: Data(repeating: 1, count: 32)), CURRENT_TIMESTAMP)
                """)
                .run()
            for id in [artifact, siblingArtifact] {
                let reference = ArtifactReference(
                    id: id,
                    ownerID: participant,
                    purpose: .recording,
                    digest: String(repeating: "0", count: 64),
                    byteCount: 1,
                    scope: .participantSource(.init(participantID: participant, sourceBindingID: source))
                )
                try await StoredArtifact(reference: reference, expiresAt: Date()).save(on: database)
            }
        }

        private func insertSource(_ id: UUID, repository: String, on sql: any SQLDatabase) async throws {
            let keyID = UUID()
            let root = TestApp.participantIssuer + "/trove/sources/" + id.uuidString.lowercased()
            let namespaces = try SourceIdentityNamespaces.assign(root: root, keyID: keyID)
            try await sql.raw("""
                INSERT INTO public.source_bindings (id, participant_id, key_id, key_epoch, repository_kind, kind, identifier_root,
                    event_identifier_system, participant_identifier_system, participant_identifier_value, created_at)
                VALUES (\(bind: id), \(bind: participant), \(bind: keyID), '1', \(bind: repository), 'participant-app', \(bind: root),
                    \(bind: namespaces.recordVersion.rawValue), \(bind: TestApp.participantIssuer + "/trove/participants"),
                    \(bind: participant.uuidString.lowercased()), CURRENT_TIMESTAMP)
                """)
                .run()
        }
    }

    private static func studyArtifactEnrollments(participant: UUID, studies: [UUID], on database: any Database) async throws -> [UUID] {
        var ids: [UUID] = []
        for study in studies {
            let enrollment = Enrollment(participantId: participant, studyId: study, currentRevision: 1)
            try await enrollment.save(on: database)
            ids.append(try enrollment.requireID())
        }
        return ids
    }

    private static func studyArtifact(
        _ purpose: ArtifactReference.Purpose, owner: UUID, fixture: Fixture, on database: any Database
    ) async throws -> UUID {
        let id = UUID()
        let reference = ArtifactReference(
            id: id,
            ownerID: owner,
            purpose: purpose,
            digest: String(repeating: "0", count: 64),
            byteCount: 1,
            scope: .study(.init(studyID: fixture.first, groupID: fixture.team))
        )
        try await StoredArtifact(reference: reference, expiresAt: Date()).save(on: database)
        return id
    }

    @Test
    func artifactAndSourceRestrictionsPreserveIndependentScopes() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture(), first = ArtifactOwner(), second = ArtifactOwner()
            let gates = try await fixture.install(on: app)
            let registration = UUID()
            try await first.install(on: app.db, registration: registration)
            try await second.install(on: app.db, registration: registration)
            let probe = try fixture.probe(first.artifactKey)
            try await probe.register(on: gates)
            #expect(try await probe.pendingCount(on: gates) == 3)
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.effect(RecoveryGateScopes(read: [first.artifactKey])) { _ in }
            }
            await #expect(throws: RecoveryGateError.pending) { try await fixture.probe(first.sourceKey).register(on: gates) }
            await #expect(throws: RecoveryGateError.pending) { try await fixture.probe(first.participantKey).register(on: gates) }
            try await gates.effect(RecoveryGateScopes(read: [first.siblingArtifactKey, second.artifactKey, fixture.child])) { _ in }
            try await fixture.probe(first.siblingSourceKey).register(on: gates)
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.effect(RecoveryGateScopes(read: [first.siblingSourceKey])) { _ in }
            }
            try await fixture.probe(second.participantKey).register(on: gates)
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.effect(RecoveryGateScopes(read: [second.artifactKey])) { _ in }
            }
            try await gates.effect(RecoveryGateScopes(read: [first.siblingArtifactKey])) { _ in }
        }
    }

    @Test
    func artifactLockAllowsSharingAncestorsAndIndependentArtifacts() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture(), owner = ArtifactOwner()
            let gates = try await fixture.install(on: app)
            try await owner.install(on: app.db, registration: UUID())
            try await gates.effect(RecoveryGateScopes(read: [owner.artifactKey, owner.siblingArtifactKey])) { _ in }
            let sql = try #require(app.db as? any SQLDatabase)
            let scopes = try RecoveryGateScopes(write: [owner.artifactKey])
            try await gates.effect(scopes) { _ in
                let shared = try await sql.raw("SELECT scope_id FROM public.recovery_scopes FOR SHARE SKIP LOCKED").all()
                #expect(Set(try shared.map { try $0.decode(column: "scope_id", as: UUID.self) }) == [
                    owner.participant, owner.source, owner.siblingArtifact
                ])
                let exclusive = try await sql.raw("SELECT scope_id FROM public.recovery_scopes FOR UPDATE SKIP LOCKED").all()
                #expect(try exclusive.map { try $0.decode(column: "scope_id", as: UUID.self) } == [owner.siblingArtifact])
                try await gates.effect(RecoveryGateScopes(write: [owner.siblingArtifactKey])) { _ in }
            }
        }
    }

    @Test
    func studyArtifactUsesExistingStudyAndTeamAncestors() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let artifact = UUID()
            let reference = ArtifactReference(
                id: artifact,
                ownerID: fixture.first,
                purpose: .publication,
                digest: String(repeating: "0", count: 64),
                byteCount: 1,
                scope: .study(.init(studyID: fixture.first, groupID: fixture.team))
            )
            try await StoredArtifact(reference: reference, expiresAt: Date()).save(on: app.db)
            let key = RecoveryScopeID.studyArtifact(team: fixture.team, study: fixture.first, artifact: artifact)
            let probe = try fixture.probe(key)
            try await probe.register(on: gates)
            #expect(try await probe.pendingCount(on: gates) == 3)
            await #expect(throws: RecoveryGateError.pending) { try await fixture.probe(fixture.child).register(on: gates) }
            await #expect(throws: RecoveryGateError.pending) { try await fixture.probe(.team(fixture.team)).register(on: gates) }
            try await gates.effect(RecoveryGateScopes(read: [fixture.child, fixture.sibling])) { _ in }
        }
    }

    @Test(arguments: [ArtifactReference.Purpose.publication, .consent, .taskResponse])
    func studyArtifactRequiresNativeOwner(_ purpose: ArtifactReference.Purpose) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let otherStudy = UUID()
            try await StudyFixtures.createStudy(on: app.db, groupId: fixture.other, id: otherStudy)
            let participant = try await ParticipantFixtures.createParticipant(on: app.db)
            let enrollments = try await Self.studyArtifactEnrollments(
                participant: participant.requireID(), studies: [fixture.first, fixture.second, otherStudy], on: app.db
            )
            let correct = purpose == .publication ? fixture.first : enrollments[0]
            let invalid = purpose == .publication
                ? [fixture.second, otherStudy, enrollments[0], UUID()]
                : [enrollments[1], enrollments[2], fixture.first, UUID()]
            let artifact = try await Self.studyArtifact(purpose, owner: correct, fixture: fixture, on: app.db)
            let key = RecoveryScopeID.studyArtifact(team: fixture.team, study: fixture.first, artifact: artifact)
            try await gates.effect(RecoveryGateScopes(read: [key])) { _ in }
            for owner in invalid {
                let id = try await Self.studyArtifact(purpose, owner: owner, fixture: fixture, on: app.db)
                let wrong = RecoveryScopeID.studyArtifact(team: fixture.team, study: fixture.first, artifact: id)
                await #expect(throws: RecoveryGateError.invalid) { try await fixture.probe(wrong).register(on: gates) }
            }
            let wrongOwner = invalid[0]
            await #expect(throws: RecoveryGateError.invalid) {
                try await gates.effect(RecoveryGateScopes(write: [key])) { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await sql.raw("""
                        UPDATE public.stored_artifacts SET owner_id = \(bind: wrongOwner) WHERE id = \(bind: artifact)
                        """)
                        .run()
                }
            }
            #expect(try await StoredArtifact.find(artifact, on: app.db)?.ownerID == correct)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM public.recovery_pending").all().isEmpty)
        }
    }

    @Test
    func sharedRegistrationUUIDHasIndependentParticipantLocks() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture(), first = ArtifactOwner(), second = ArtifactOwner()
            let gates = try await fixture.install(on: app)
            let registration = UUID()
            try await first.install(on: app.db, registration: registration)
            try await second.install(on: app.db, registration: registration)
            try await fixture.probe(first.installation(registration)).register(on: gates)
            await #expect(throws: RecoveryGateError.pending) {
                try await gates.effect(RecoveryGateScopes(read: [first.installation(registration)])) { _ in }
            }
            try await fixture.probe(second.installation(registration)).register(on: gates)
            try await gates.effect(RecoveryGateScopes(read: [first.artifactKey, second.artifactKey])) { _ in }
        }
    }

    @Test
    func privateGateRejectsIncompleteAndRepeatedTypedKeys() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture(), owner = ArtifactOwner()
            let gates = try await fixture.install(on: app)
            try await owner.install(on: app.db, registration: UUID())
            let parent = """
                {"participant":"\(owner.participant)","writing":false}
                """
            let child = """
                {"participant":"\(owner.participant)","source":"\(owner.source)","writing":true}
                """
            let badKeys = ["[\(child)]", "[\(parent),\(child),\(child)]"]
            for keys in badKeys {
                let status = try await gates.transaction { _, sql in
                    try await sql.raw("""
                        SELECT public.trove_recovery_gate('effect', \(bind: fixture.writer.environmentID),
                            \(bind: fixture.writer.datasetGeneration), \(bind: gates.databaseEpoch), \(bind: keys)::text::jsonb,
                            NULL, NULL, NULL) AS status
                        """)
                        .first(decodingColumn: "status", as: String.self)
                }
                #expect(status == "invalid")
            }
            try await gates.effect(RecoveryGateScopes(read: [owner.sourceKey])) { _ in }
        }
    }

    @Test
    func realOwnerAncestryAndMissingIdentityAreChecked() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture(), first = ArtifactOwner(), second = ArtifactOwner()
            let gates = try await fixture.install(on: app)
            let registration = UUID()
            try await first.install(on: app.db, registration: registration)
            try await second.install(on: app.db, registration: registration)
            let invalid: [RecoveryScopeID] = [
                .source(participant: second.participant, source: first.source),
                .installation(participant: first.participant, source: first.siblingSource, registration: registration),
                .sourceArtifact(participant: second.participant, source: second.source, artifact: first.artifact),
                .studyArtifact(team: fixture.team, study: fixture.first, artifact: first.artifact)
            ]
            for key in invalid {
                await #expect(throws: RecoveryGateError.invalid) { try await fixture.probe(key).register(on: gates) }
            }
            let missing: [RecoveryScopeID] = [
                .participant(UUID()), .source(participant: first.participant, source: UUID()),
                .installation(participant: first.participant, source: first.source, registration: UUID()),
                .sourceArtifact(participant: first.participant, source: first.source, artifact: UUID())
            ]
            for key in missing {
                await #expect(throws: RecoveryGateError.missingTarget) { try await fixture.probe(key).register(on: gates) }
            }
            try await gates.effect(RecoveryGateScopes(read: [first.artifactKey, first.installation(registration)])) { _ in }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM public.recovery_pending").all().isEmpty)
        }
    }
}
