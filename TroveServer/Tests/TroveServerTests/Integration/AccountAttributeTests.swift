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
import VaporTesting


struct AccountAttributeTests {
    typealias Observation = Components.Schemas.AccountAttributeObservation

    private struct DisclosureEvidence: Equatable {
        let receiptID: UUID
        let observationID: UUID
        let consentID: UUID
        let revision: Int
    }

    @Test
    func lateOlderReadsJoinTheHistoryAcrossInstallations() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let now = Date()
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.verifyOrder(fixture: fixture, app: app, sql: sql, now: now)
            }
        }
    }

    @Test
    func forwardSkewBoundaryIsFiveMinutesAndConfigurable() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func admits(_ offset: TimeInterval, skew: TimeInterval = AccountAttributeSettings.defaultForwardSkew) -> Bool {
            (try? AccountAttributeStore.validate(Self.read(.bloodType, "1", at: now.addingTimeInterval(offset)), at: now, forwardSkew: skew)) != nil
        }
        #expect(admits(300))
        #expect(!admits(300.001))
        #expect(admits(-400 * 86_400))
        #expect(admits(0, skew: 0) && !admits(0.001, skew: 0))
        #expect(admits(3600, skew: 3600) && !admits(3601, skew: 3600))
    }

    @Test
    func lastWithdrawalKeepsAccountHistoryAndRefusesStudyDisclosure() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let now = Date()
            let oldest = Self.read(.bloodType, "1", at: now.addingTimeInterval(-800 * 86_400))
            let latest = Self.read(.bloodType, "3", at: now.addingTimeInterval(-60))
            let late = Self.read(.bloodType, "2", at: now.addingTimeInterval(-120))
            func write(_ observation: Observation) async throws {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await AccountAttributeStore.observe(
                        observation, sourceID: fixture.source.id, proof: fixture.installation, settings: Self.settings(maximum: 3), on: app.db
                    )
                }
            }
            try await write(oldest)
            try await write(latest)
            try await Self.disclose(fixture: fixture, app: app)
            for enrollment in fixture.enrollmentIDs.reversed() {
                _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                }
            }
            try await write(late)
            try await write(oldest)
            try await write(latest)
            let conflicting = Observation(observationId: oldest.observationId, attribute: .bloodType, observedAt: oldest.observedAt, value: "4")
            await #expect { try await write(conflicting) } throws: { ($0 as? ServerError)?.status.code == 409 }

            try await Self.expectHistory([oldest, late, latest], participantID: fixture.source.participantID, on: sql)
            #expect(try await sql.raw("SELECT 1 FROM account_attribute_observations").all().count == 3)
            #expect(try await sql.raw("SELECT 1 FROM audit_events WHERE action = 'account.attribute.observed'").all().count == 3)

            try await Self.expectUnavailableAttribute(fixture: fixture, app: app, bearer: bearer)
            _ = try await Self.expectDisclosure(of: latest, on: sql)
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func observationsPerAttributeAreBounded() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                func write(_ attribute: Components.Schemas.AccountAttribute) async throws {
                    try await AccountAttributeStore.observe(
                        Self.read(attribute, "1", at: Date()),
                        sourceID: fixture.source.id,
                        proof: fixture.installation,
                        settings: Self.settings(maximum: 2),
                        on: app.db
                    )
                }
                try await write(.bloodType)
                try await write(.bloodType)
                await #expect { try await write(.bloodType) } throws: { ($0 as? ServerError)?.status.code == 409 }
                for attribute in [Components.Schemas.AccountAttribute.biologicalSex, .fitzpatrickSkinType, .wheelchairUse] {
                    try await write(attribute)
                }
                try await AccountAttributeStore.observe(
                    Self.read(.dateOfBirth, "2000-02-29"),
                    sourceID: fixture.source.id,
                    proof: fixture.installation,
                    settings: Self.settings(maximum: 2),
                    on: app.db
                )
                let sql = try #require(app.db as? any SQLDatabase)
                let rows = try await sql.raw("SELECT DISTINCT attribute FROM account_attribute_observations").all()
                #expect(try Set(rows.map { try $0.decode(column: "attribute", as: String.self) }) == [
                    "biologicalSex", "bloodType", "dateOfBirth", "fitzpatrickSkinType", "wheelchairUse"
                ])
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func configuredExpiryRemovesTheValueAndPreservesDisclosureEvidence() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant")) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 0.125)
            let old = Self.read(.bloodType, "3", at: now.addingTimeInterval(-800 * 86_400))
            let recent = Self.read(.bloodType, "2", at: now.addingTimeInterval(-30))
            try await Self.post(old, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .noContent)
            #expect(try await AccountAttributeStore.retention(on: sql) == nil)
            try await AccountAttributeRetention.purge(on: app.db)
            try await Self.expectHistory([old], participantID: fixture.source.participantID, on: sql)
            try await Self.disclose(fixture: fixture, app: app)
            let receipt = try await Self.expectDisclosure(of: old, on: sql)
            try await Self.post(old, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .noContent)

            try await sql.raw("UPDATE account_attribute_policy SET retention_us = 3600000000 WHERE id = 1").run()
            try await Self.expectHistory([], participantID: fixture.source.participantID, on: sql)
            try await Self.post(old, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .conflict)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await AccountAttributeStore.observe(
                    recent, sourceID: fixture.source.id, proof: fixture.installation, settings: Self.settings(maximum: 1), on: app.db
                )
            }
            #expect(try await sql.raw("SELECT 1 FROM account_attribute_observations").all().count == 2)
            try await AccountAttributeRetention.purge(on: app.db)
            try await Self.post(old, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .conflict)
            try await Self.expectHistory([recent], participantID: fixture.source.participantID, on: sql)
            let reused = Observation(observationId: old.observationId, attribute: .bloodType, observedAt: now, value: "4")
            try await Self.post(reused, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .conflict)
            #expect(try await sql.raw("SELECT 1 FROM audit_events WHERE action = 'account.attribute.observed'").all().count == 2)
            let retainedReceipt = try await Self.expectDisclosure(of: old, on: sql)
            #expect(retainedReceipt == receipt)
            #expect(try await sql.raw("SELECT 1 FROM account_attribute_observations").all().count == 1)
        }
    }

    @Test
    func exactRetrySurvivesTighterSkewButRequiresAnActiveInstallation() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant")) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let second = UUID()
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[SourceBindingService.self].registerSource(registrationID: second)
            }
            let future = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 240).rounded(.down))
            let observation = Self.read(.bloodType, "1", at: future)
            try await Self.post(observation, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .noContent)
            try await Self.post(observation, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .noContent)
            try await Self.verifyTighterSkew(observation, fixture: fixture, on: app)
            try await app.test(.POST, "\(apiBasePath)/participant/source-installations/\(fixture.installationID)/revoke", beforeRequest: {
                $0.bearerAuth(bearer)
            }) { response in
                #expect(response.status == .ok)
            }
            try await Self.post(observation, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .conflict)
            let recent = Self.read(.bloodType, "2")
            try await Self.post(recent, installation: fixture.installationID, fixture: fixture, receiver: (app, bearer), expecting: .conflict)
            try await Self.post(recent, installation: second, fixture: fixture, receiver: (app, bearer), expecting: .noContent)
            let sql = try #require(app.db as? any SQLDatabase)
            let rows = try await sql.raw("SELECT registration_id FROM account_attribute_observations").all()
            #expect(try rows.map { try $0.decode(column: "registration_id", as: UUID.self) }.sorted() == [fixture.installationID, second].sorted())
            #expect(try await sql.raw("SELECT 1 FROM audit_events WHERE action = 'account.attribute.observed'").all().count == 2)
        }
    }

    @Test
    func disclosureRequiresCurrentStudyConsentAndDeploymentPermission() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let enrollment = fixture.enrollmentIDs[0]
            try await Self.acceptScope(fixture: fixture, on: app)
            func status(study: UUID, enrollment: UUID, name: String, expected: HTTPResponseStatus) async throws {
                let route = "\(apiBasePath)/studies/\(study)/enrollments/\(enrollment)/account-attributes/\(name)"
                try await app.test(.GET, route, beforeRequest: { $0.bearerAuth(bearer) }) { response in
                    #expect(response.status == expected)
                    if expected == .ok {
                        #expect(response.headers.first(name: .cacheControl) == "no-store")
                        #expect((try? response.content.decode(Components.Schemas.AccountAttributeValue.self))?.value == "2")
                    }
                }
            }
            try await status(study: study, enrollment: enrollment, name: "bloodType", expected: .ok)
            let noHistory = "\(apiBasePath)/studies/\(study)/enrollments/\(enrollment)/account-attributes/bloodType/history"
            try await app.test(.GET, noHistory, beforeRequest: { $0.bearerAuth(bearer) }) { response in
                #expect(response.status == .notFound)
            }
            try await status(study: study, enrollment: enrollment, name: "dateOfBirth", expected: .notFound)
            try await status(study: fixture.studyIDs[1], enrollment: fixture.enrollmentIDs[1], name: "bloodType", expected: .notFound)
            try await status(study: fixture.studyIDs[1], enrollment: enrollment, name: "bloodType", expected: .notFound)
            try await Self.verifyBirthDateAuthority(fixture: fixture, on: app)
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
            }
            try await status(study: study, enrollment: enrollment, name: "bloodType", expected: .notFound)
        }
    }
}


extension AccountAttributeTests {
    /// Another replica accepted the consent with a clock that runs ahead of this server.
    @Test
    func disclosureWaitsForTheRecordedConsentTime() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app)
            let current = try #require(
                try await ConsentRepository(database: app.db).findConsentRecord(enrollmentId: fixture.enrollmentIDs[0], revision: 2)
            )
            let consent = try current.requireID()
            let accepted = try #require(current.createdAt)
            let sql = try #require(app.db as? any SQLDatabase)
            func disclosures() async throws -> Int { try await sql.raw("SELECT receipt_id FROM account_attribute_disclosures").all().count }

            try await ClinicalEventBatchTests.setAcceptance(Date().addingTimeInterval(60), consent: consent, on: app.db)
            await #expect {
                try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader)
            } throws: { ServerError.isClockDeferral($0) }
            #expect(try await disclosures() == 0)

            try await ClinicalEventBatchTests.setAcceptance(accepted, consent: consent, on: app.db)
            #expect(try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader).value == "2")
            #expect(try await disclosures() == 1)
        }
    }
}


extension AccountAttributeTests {
    static let reader = accountAttributeReader(membership: "Test Group", dataReader: "Test Group")

    static func accountAttributeReader(membership: String, dataReader: String) -> AuthContext {
        AuthContext(
            issuer: TestApp.issuer,
            subject: "reader",
            email: "reader@example.test",
            roles: [TestApp.researcherRole],
            groups: ["/\(membership)/researcher", "/\(dataReader)/data-reader"],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
    }

    static func settings(maximum: Int = AccountAttributeSettings.defaultMaximumObservations) throws -> AccountAttributeSettings {
        try AccountAttributeSettings(maximumObservations: maximum)
    }

    static func grantRuntime(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("GRANT SELECT, INSERT ON public.account_attribute_observations TO \(ident: role)").run()
        try await sql.raw("GRANT INSERT ON public.account_attribute_disclosures TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT ON public.account_attribute_policy TO \(ident: role)").run()
        try await sql.raw("GRANT DELETE ON public.expired_account_attribute_observations TO \(ident: role)").run()
    }

    private static func verifyBirthDateAuthority(fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        let service = app.grove[StudyService.self]
        try await AuthContext.$current.withValue(Self.reader) {
            for setting in [[], [fixture.studyIDs[1]]] as [Set<UUID>] {
                await #expect {
                    try await service.currentAccountAttribute(
                        .dateOfBirth, studyID: fixture.studyIDs[0], enrollmentID: fixture.enrollmentIDs[0], birthDateStudies: setting
                    )
                } throws: { ($0 as? ServerError)?.status.code == 404 }
            }
            let value = try await service.currentAccountAttribute(
                .dateOfBirth,
                studyID: fixture.studyIDs[0],
                enrollmentID: fixture.enrollmentIDs[0],
                birthDateStudies: [fixture.studyIDs[0]]
            )
            #expect(value.value == "2000-02-29")
            await #expect {
                try await service.currentAccountAttribute(
                    .dateOfBirth,
                    studyID: fixture.studyIDs[1],
                    enrollmentID: fixture.enrollmentIDs[1],
                    birthDateStudies: [fixture.studyIDs[1]]
                )
            } throws: { ($0 as? ServerError)?.status.code == 404 }
        }
    }

    private static func verifyOrder(
        fixture: ClinicalEventStoreTests.Fixture, app: Application, sql: any SQLDatabase, now: Date
    ) async throws {
        let secondID = UUID()
        let source = try await app.grove[SourceBindingService.self].registerSource(registrationID: secondID)
        #expect(source.id == fixture.source.id)
        let second = try SourceBindingFixture.proof(secondID)
        func write(_ observation: Observation, _ installation: SourceInstallationProof) async throws {
            try await AccountAttributeStore.observe(
                observation, sourceID: source.id, proof: installation, settings: Self.settings(), on: app.db
            )
        }
        func versions() async throws -> [UUID] {
            try await AccountAttributeStore.history(participantID: source.participantID, attribute: .bloodType, at: Date(), on: sql)
                .map(\.observationID)
        }
        func id(_ observation: Observation) -> UUID? { UUID(uuidString: observation.observationId) }
        let first = Self.read(.bloodType, "1", at: now.addingTimeInterval(-60))
        let repeated = Self.read(.bloodType, "1", at: now)
        let late = Self.read(.bloodType, "2", at: now.addingTimeInterval(-30))
        try await write(first, fixture.installation)
        // An unchanged reread from the second installation starts no version.
        try await write(repeated, second)
        #expect(try await versions() == [first].compactMap(id))
        // A late upload of an older read is inserted at its read time and does not replace the newer current value.
        try await write(late, second)
        try await write(late, second)
        #expect(try await versions().compactMap { $0 } == [first, late, repeated].compactMap(id))
        var different = late
        different.value = "3"
        let conflict = different
        await #expect { try await write(conflict, second) } throws: { ($0 as? ServerError)?.status.code == 409 }
        await #expect { try await write(late, fixture.installation) } throws: { ($0 as? ServerError)?.status.code == 409 }
        // Equal read times break by installation UUID, so every server reaches the same current value.
        let tied = Self.read(.bloodType, "3", at: now)
        try await write(tied, fixture.installation)
        let ordered = fixture.installationID.uuidString < secondID.uuidString ? [tied, repeated] : [repeated, tied]
        #expect(try await versions().compactMap { $0 } == ([first, late] + ordered).compactMap(id))
        let count = try #require(try await sql.raw("SELECT COUNT(*) AS n FROM account_attribute_observations").first())
        #expect(try count.decode(column: "n", as: Int.self) == 4)
        try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
    }
}


extension AccountAttributeTests {
    private static func post(
        _ observation: Observation,
        installation: UUID,
        fixture: ClinicalEventStoreTests.Fixture,
        receiver: (Application, String?),
        expecting status: HTTPResponseStatus
    ) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TroveDateTranscoder().encode(date))
        }
        let body = try encoder.encode(observation)
        let path = "\(apiBasePath)/participant/sources/\(fixture.source.id)/account-attributes"
        try await receiver.0.test(.POST, path, beforeRequest: { request in
            request.bearerAuth(receiver.1)
            request.sourceInstallation(installation)
            request.headers.contentType = .json
            request.body = .init(data: body)
        }) { response in
            #expect(response.status == status)
        }
    }

    private static func verifyTighterSkew(_ observation: Observation, fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        let tight = try AccountAttributeSettings(forwardSkewSeconds: "0", birthDateStudies: nil)
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await AccountAttributeStore.observe(
                observation, sourceID: fixture.source.id, proof: fixture.installation, settings: tight, on: app.db
            )
            let unseen = Self.read(.bloodType, "1", at: observation.observedAt)
            await #expect {
                try await AccountAttributeStore.observe(unseen, sourceID: fixture.source.id, proof: fixture.installation, settings: tight, on: app.db)
            } throws: { ($0 as? ServerError)?.status.code == 400 }
        }
    }

    static func expectHistory(_ expected: [Observation], participantID: UUID, on sql: any SQLDatabase) async throws {
        let history = try await AccountAttributeStore.history(participantID: participantID, attribute: .bloodType, at: Date(), on: sql)
        #expect(history.map(\.observationID) == expected.compactMap { UUID(uuidString: $0.observationId) })
        #expect(history.map(\.value.value) == expected.map(\.value))
        let times = try history.map { try AccountAttributeStore.microseconds($0.value.observedAt) }
        #expect(try times == expected.map { try AccountAttributeStore.microseconds($0.observedAt) })
    }

    private static func expectDisclosure(of observation: Observation, on sql: any SQLDatabase) async throws -> DisclosureEvidence {
        let links = try await sql.raw("""
            SELECT d.receipt_id, d.observation_id, d.consent_id, c.revision FROM account_attribute_disclosures d
            JOIN enrollment_consents c ON c.id = d.consent_id
            JOIN audit_events a ON a.target_id = d.receipt_id AND a.action = 'account.attribute.disclosed'
            """)
            .all()
        let link = try #require(links.first)
        let evidence = try DisclosureEvidence(
            receiptID: link.decode(column: "receipt_id", as: UUID.self),
            observationID: link.decode(column: "observation_id", as: UUID.self),
            consentID: link.decode(column: "consent_id", as: UUID.self),
            revision: link.decode(column: "revision", as: Int.self)
        )
        #expect(evidence.observationID == UUID(uuidString: observation.observationId))
        #expect(evidence.revision == 2)
        #expect(try await sql.raw("SELECT 1 FROM account_attribute_disclosures").all().count == 1)
        #expect(try await sql.raw("SELECT 1 FROM audit_events WHERE action = 'account.attribute.disclosed'").all().count == 1)
        return evidence
    }

    static func expectUnavailableAttribute(fixture: ClinicalEventStoreTests.Fixture, app: Application, bearer: String?) async throws {
        let route = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/enrollments/\(fixture.enrollmentIDs[0])/account-attributes/bloodType"
        try await app.test(.GET, route, beforeRequest: { $0.bearerAuth(bearer) }) { response in
            #expect(response.status == .notFound)
            let body = try JSONSerialization.jsonObject(with: Data(response.body.readableBytesView))
            let problem = try #require(body as? [String: Any])
            #expect(Set(problem.keys) == ["status", "title", "detail"])
            #expect(problem["status"] as? Int == 404)
            #expect(problem["title"] as? String == "Not Found")
            #expect(problem["detail"] as? String == "Account attribute unavailable")
        }
        try await app.test(.GET, route + "/history", beforeRequest: { $0.bearerAuth(bearer) }) { response in
            #expect(response.status == .notFound)
        }
    }

    private static func disclose(fixture: ClinicalEventStoreTests.Fixture, app: Application) async throws {
        try await acceptScope(fixture: fixture, on: app, observe: false)
        let current = try await discloseBloodType(fixture: fixture, app: app, as: Self.reader)
        #expect(current.value == "3")
    }

    static func discloseBloodType(
        fixture: ClinicalEventStoreTests.Fixture, app: Application, as actor: AuthContext
    ) async throws -> Components.Schemas.AccountAttributeValue {
        try await AuthContext.$current.withValue(actor) {
            try await app.grove[StudyService.self].currentAccountAttribute(
                .bloodType, studyID: fixture.studyIDs[0], enrollmentID: fixture.enrollmentIDs[0], birthDateStudies: []
            )
        }
    }

    static func acceptScope(fixture: ClinicalEventStoreTests.Fixture, on app: Application, observe: Bool = true) async throws {
        let study = fixture.studyIDs[0]
        let enrollment = fixture.enrollmentIDs[0]
        let consent = """
            <toggle id="account-attribute-bloodType">Share blood type.</toggle>

            <toggle id="account-attribute-dateOfBirth">Share birth date.</toggle>
            """
        _ = try await PublishedStudyFixtures.createPublishedStudy(
            on: app.db, studyId: study, revision: 2, consentSnapshot: .init([.enUS: consent])
        )
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let service = app.grove[ConsentService.self]
            let (presentation, version) = try await service.getPresentation(enrollmentId: enrollment, locale: "en-US", revision: 2)
            _ = try await service.createConsent(
                enrollmentId: enrollment,
                commandID: UUID(),
                expectedEnrollmentVersion: version,
                reviewedRevision: 2,
                presentationProof: .init(presentationID: presentation.presentationID, locale: presentation.locale, digest: presentation.digest),
                userResponses: .init(toggles: ["account-attribute-bloodType": true, "account-attribute-dateOfBirth": true]),
                pdfData: Data("%PDF-1.4 Synthetic consent evidence".utf8),
                reviewedBundleDigest: ConsentRequestFixtures.bundleDigest(on: app.db, enrollmentID: enrollment, revision: 2),
                clientCapabilities: ConsentRequestFixtures.capabilities
            )
            for observation in observe ? [Self.read(.bloodType, "2"), Self.read(.dateOfBirth, "2000-02-29")] : [] {
                try await AccountAttributeStore.observe(
                    observation, sourceID: fixture.source.id, proof: fixture.installation, settings: Self.settings(), on: app.db
                )
            }
        }
    }

    static func read(_ attribute: Components.Schemas.AccountAttribute, _ value: String, at time: Date = .now) -> Observation {
        .init(observationId: UUID().uuidString, attribute: attribute, observedAt: time, value: value)
    }
}
