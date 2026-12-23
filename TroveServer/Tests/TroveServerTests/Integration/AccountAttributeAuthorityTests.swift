//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor


extension AccountAttributeTests {
    private static func otherAttributeOwner(email: String) -> AuthContext {
        .init(
            issuer: TestApp.participantIssuer,
            subject: "other-owner",
            email: email,
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
    }

    private static func expectForeignKeyRefusal(
        _ observation: Observation, participantID: UUID, source: UUID, installation: UUID, on sql: any SQLDatabase
    ) async throws {
        let observed = try AccountAttributeStore.microseconds(observation.observedAt)
        await #expect {
            try await sql.raw("""
                INSERT INTO account_attribute_observations
                (participant_id, source_id, registration_id, observation_id, attribute, value, observed_us)
                VALUES (\(bind: participantID), \(bind: source), \(bind: installation), \(bind: UUID()), 'bloodType', '2', \(bind: observed))
                """)
                .run()
        } throws: { error in
            (error as? PSQLError)?.serverInfo?[.sqlState] == "23503"
                || (error as? SQLiteError)?.reason == .constraintForeignKeyFailed
        }
    }

    private static func expectNoReceipt(on sql: any SQLDatabase) async throws {
        #expect(try await sql.raw("SELECT 1 FROM account_attribute_disclosures").all().isEmpty)
        #expect(try await sql.raw("SELECT 1 FROM audit_events WHERE action = 'account.attribute.disclosed'").all().isEmpty)
    }

    @Test
    func closedStudyDoesNotDiscloseAnObservationReadAfterClosure() async throws {
        try await PublicationWorkflowFixtures.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app, observe: false)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let prior = try await StudyLifecycle.current(studyID: study, on: app.db, lock: nil, requireStored: true)
            let lifecycleActor = AuthContext(
                issuer: TestApp.researcherIssuer,
                subject: "lifecycle-admin",
                email: "admin@example.test",
                roles: [TestApp.researcherRole],
                groups: ["/Test Group/admin"],
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole,
                executingClientID: KeycloakClientPolicy.defaultDashboardClientID
            )
            let closure = try await AuthContext.$current.withValue(lifecycleActor) {
                try await service.transitionLifecycle(studyID: study, .init(
                    command: .closeDataCollection,
                    reason: "Scheduled collection ended",
                    policyReference: nil,
                    expectedVersion: prior.version,
                    commandID: UUID()
                ))
            }
            let closedAt = try #require(closure.state.dataCollectionClosedAt)
            let observation = Self.read(.bloodType, "3", at: closedAt.addingTimeInterval(1))
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await AccountAttributeStore.observe(
                    observation, sourceID: fixture.source.id, proof: fixture.installation, settings: Self.settings(), on: app.db
                )
            }
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.expectHistory([observation], participantID: fixture.source.participantID, on: sql)
            try await Self.expectUnavailableAttribute(fixture: fixture, app: app, bearer: bearer)
            try await Self.expectNoReceipt(on: sql)
        }
    }

    @Test
    func disclosureRequiresByteExactOwningTeamPaths() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app)
            let studyID = fixture.studyIDs[0]
            let study = try #require(try await Study.find(studyID, on: app.db))
            let team = try #require(try await Group.find(study.$group.id, on: app.db))
            let exact = "Caf\u{00E9}"
            let alternate = "Cafe\u{0301}"
            #expect(exact == alternate)
            #expect(!exact.utf8.elementsEqual(alternate.utf8))
            team.name = exact
            try await team.save(on: app.db)

            let sql = try #require(app.db as? any SQLDatabase)
            for paths in [[alternate, exact], [exact, alternate], [alternate, alternate]] {
                let actor = Self.accountAttributeReader(membership: paths[0], dataReader: paths[1])
                // The original comparison accepts these canonically equivalent claims.
                try actor.checkDataAccess(groupName: exact)
                await #expect {
                    try await Self.discloseBloodType(fixture: fixture, app: app, as: actor)
                } throws: { ($0 as? ServerError)?.status.code == 403 }
            }
            try await Self.expectNoReceipt(on: sql)
            let authorized = Self.accountAttributeReader(membership: exact, dataReader: exact)
            #expect(try await Self.discloseBloodType(fixture: fixture, app: app, as: authorized).value == "2")
        }
    }

    @Test
    func receiptRequiresConsentFromTheObservationOwner() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let other = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other-owner")
            let observation = Self.read(.bloodType, "1")
            try await AuthContext.$current.withValue(Self.otherAttributeOwner(email: other.email)) {
                let installation = UUID()
                let source = try await app.grove[SourceBindingService.self].registerSource(registrationID: installation)
                try await AccountAttributeStore.observe(
                    observation, sourceID: source.id, proof: SourceBindingFixture.proof(installation), settings: Self.settings(), on: app.db
                )
            }
            let participantID = fixture.source.participantID
            let observationID = try #require(UUID(uuidString: observation.observationId))
            let receipt = UUID()
            let groupID = try #require(try await Study.find(fixture.studyIDs[0], on: app.db)?.$group.id)
            await #expect {
                try await app.db.transaction { transaction in
                    try await AuditRepository.recordDisclosureIntent(.init(
                        context: Self.reader.auditContext,
                        action: .accountAttributeDisclosed,
                        scope: .study(studyID: fixture.studyIDs[0], groupID: groupID),
                        target: .init(id: receipt)
                    ), on: transaction)
                    let writer = try #require(transaction as? any SQLDatabase)
                    try await writer.raw("""
                        INSERT INTO account_attribute_disclosures (receipt_id, participant_id, observation_id, consent_id, enrollment_id, study_id)
                        VALUES (\(bind: receipt), \(bind: participantID), \(bind: observationID), \(bind: fixture.consentIDs[0]),
                                \(bind: fixture.enrollmentIDs[0]), \(bind: fixture.studyIDs[0]))
                        """)
                        .run()
                }
            } throws: { error in
                Self.isDisclosureProvenanceFailure(error)
            }
            try await Self.expectNoReceipt(on: #require(app.db as? any SQLDatabase))
        }
    }

    @Test
    func observationProvenanceRequiresTheExactInstallationSourceAndParticipant() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let other = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other-owner")
            let otherInstallation = UUID()
            let otherSource = try await AuthContext.$current.withValue(Self.otherAttributeOwner(email: other.email)) {
                try await app.grove[SourceBindingService.self].registerSource(registrationID: otherInstallation)
            }
            let sameOwnerInstallation = UUID()
            let observation = Self.read(.bloodType, "1")
            let sameOwnerSource = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[SourceBindingService.self].registerSource(registrationID: sameOwnerInstallation, repositoryKind: .sensorKit)
            }
            #expect(sameOwnerSource.id != fixture.source.id)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await AccountAttributeStore.observe(
                    observation, sourceID: fixture.source.id, proof: fixture.installation, settings: Self.settings(), on: app.db
                )
            }
            let participantID = fixture.source.participantID
            try await Self.expectForeignKeyRefusal(
                observation, participantID: participantID, source: otherSource.id, installation: fixture.installationID, on: sql
            )
            try await Self.expectForeignKeyRefusal(
                observation, participantID: participantID, source: fixture.source.id, installation: otherInstallation, on: sql
            )
            try await Self.expectForeignKeyRefusal(
                observation, participantID: participantID, source: fixture.source.id, installation: sameOwnerInstallation, on: sql
            )
            try await Self.expectForeignKeyRefusal(
                observation, participantID: participantID, source: sameOwnerSource.id, installation: fixture.installationID, on: sql
            )
            try await Self.expectHistory([observation], participantID: participantID, on: sql)
            #expect(try await sql.raw("SELECT 1 FROM account_attribute_observations").all().count == 1)
        }
    }
}
